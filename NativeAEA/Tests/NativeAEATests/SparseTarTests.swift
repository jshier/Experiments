import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeAEA
import Testing

/// Sparse files in a tar, in the four forms GNU tar writes (macOS's `tar` writes the last): the same file from each, however
/// its map and data are cut into blocks.
@Suite(.diskLifetimes) struct SparseTarTests {
    enum Form: String, CaseIterable, Sendable { case gnu, pax00, pax01, pax10 }

    /// A sparse file: its pieces' places (ascending), and its size.
    struct Layout: Sendable, CustomTestStringConvertible {
        var name: String
        var regions: [Range<Int>]
        var size: Int
        /// Empty pieces written in the map too, as the tools write one at the end (or, macOS's `tar`, at the start).
        var marks: [Int] = []
        var testDescription: String { name }

        var stored: Int { regions.reduce(0) { $0 + $1.count } }
        /// The map as archived.
        var map: [(offset: Int, count: Int)] {
            (regions.map { ($0.lowerBound, $0.count) } + marks.map { ($0, 0) }).sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        }

        /// The pieces' bytes, no zeros among them: a byte in the wrong place shows.
        var data: [UInt8] { regions.flatMap { $0.map(Self.byte) } }
        var contents: [UInt8] {
            var bytes = [UInt8](repeating: 0, count: size)
            for region in regions {
                for index in region { bytes[index] = Self.byte(index) }
            }
            return bytes
        }

        static func byte(_ offset: Int) -> UInt8 { UInt8(truncatingIfNeeded: (offset &* 31 &+ offset >> 9) % 255 + 1) }
    }

    static let layouts = [
        Layout(name: "leading", regions: [65_536..<69_632, 300_000..<300_100], size: 300_100),
        Layout(name: "trailing", regions: [0..<4_096], size: 1_000_001, marks: [1_000_001]),
        Layout(name: "hole", regions: [], size: 700_000, marks: [0, 700_000]),
        Layout(name: "hole-unmarked", regions: [], size: 700_000),
        Layout(name: "empty", regions: [], size: 0),
        Layout(name: "whole", regions: [0..<3_000], size: 3_000),
        Layout(name: "adjacent", regions: [512..<1_024, 1_024..<2_048, 4_096..<4_097], size: 5_000, marks: [2_048]),
        // Four pieces in GNU's header, then 21 in a block, then more.
        Layout(name: "four", regions: (0..<4).map { ($0 * 8_192)..<($0 * 8_192 + 512) }, size: 32_768),
        Layout(name: "five", regions: (0..<5).map { ($0 * 8_192)..<($0 * 8_192 + 512) }, size: 33_281, marks: [33_281]),
        Layout(name: "twenty-five", regions: (0..<25).map { ($0 * 8_192 + 1)..<($0 * 8_192 + 513) }, size: 204_800),
        Layout(name: "many", regions: (0..<200).map { ($0 * 8_192 + 4_096)..<($0 * 8_192 + 4_096 + $0 % 7 + 1) }, size: 1_638_400),
    ]

    // MARK: Building

    /// `block` with its checksum computed again.
    static func resummed(_ block: [UInt8]) -> [UInt8] {
        var block = block
        block.replaceSubrange(148..<156, with: [UInt8](repeating: 0x20, count: 8))
        let sum = String(block.reduce(0) { $0 + Int($1) }, radix: 8)
        block.replaceSubrange(148..<156, with: Array((String(repeating: "0", count: 6 - sum.count) + sum).utf8) + [0, 0x20])
        return block
    }

    /// GNU's 12-byte number: octal, or base 256 for one past it.
    static func number(_ value: Int) -> [UInt8] {
        guard value < 1 << 33 else { return TarEdgeTests.base256(value, width: 12) }
        let digits = String(value, radix: 8)
        return Array((String(repeating: "0", count: 11 - digits.count) + digits).utf8) + [0]
    }

    /// The entry `name` in `form`, with `map` (any numbers), `size`, and `data` (its stored bytes; `stored`, what its header
    /// says of them).
    static func entry(
        _ form: Form, _ name: String, map: [(offset: Int, count: Int)], size: Int, data: [UInt8], stored: Int? = nil,
        records more: [(String, [UInt8])] = []
    ) -> [UInt8] {
        let decimal = { (value: Int) in Array(String(value).utf8) }
        let padded = TarEdgeTests.padded(data), hidden = "GNUSparseFile.7/\(name)"
        switch form {
        case .gnu:
            func pieces(_ part: ArraySlice<(offset: Int, count: Int)>, of room: Int) -> [UInt8] {
                let bytes = part.flatMap { number($0.offset) + number($0.count) }
                return bytes + [UInt8](repeating: 0, count: 24 * room - bytes.count)
            }
            var header = TarEdgeTests.header(name, size: stored ?? data.count, type: "S")
            header.replaceSubrange(257..<265, with: Array("ustar  \0".utf8))
            header.replaceSubrange(386..<482, with: pieces(map.prefix(4), of: 4))
            header[482] = map.count > 4 ? 1 : 0
            header.replaceSubrange(483..<495, with: number(size))
            var blocks: [UInt8] = []
            var rest = map.dropFirst(4)
            while !rest.isEmpty {
                blocks += pieces(rest.prefix(21), of: 21)
                rest = rest.dropFirst(21)
                blocks += [rest.isEmpty ? 0 : 1] + [UInt8](repeating: 0, count: 7)
            }
            return (more.isEmpty ? [] : TarEdgeTests.pax(more)) + resummed(header) + blocks + padded
        case .pax00:
            var records = [("GNU.sparse.size", decimal(size)), ("GNU.sparse.numblocks", decimal(map.count))]
            for piece in map {
                records += [("GNU.sparse.offset", decimal(piece.offset)), ("GNU.sparse.numbytes", decimal(piece.count))]
            }
            return TarEdgeTests.pax(records + more) + TarEdgeTests.header(name, size: stored ?? data.count) + padded
        case .pax01:
            let list = map.map { "\($0.offset),\($0.count)" }.joined(separator: ",")
            let records = [
                ("GNU.sparse.size", decimal(size)), ("GNU.sparse.numblocks", decimal(map.count)), ("GNU.sparse.name", Array(name.utf8)),
                ("GNU.sparse.map", Array(list.utf8)),
            ]
            return TarEdgeTests.pax(records + more) + TarEdgeTests.header(hidden, size: stored ?? data.count) + padded
        case .pax10:
            let records = [
                ("GNU.sparse.major", decimal(1)), ("GNU.sparse.minor", decimal(0)), ("GNU.sparse.name", Array(name.utf8)),
                ("GNU.sparse.realsize", decimal(size)),
            ]
            let text = TarEdgeTests.padded(Array("\(map.count)\n".utf8) + map.flatMap { decimal($0.offset) + [0x0A] + decimal($0.count) + [0x0A] })
            return TarEdgeTests.pax(records + more) + TarEdgeTests.header(hidden, size: text.count + (stored ?? data.count)) + text + padded
        }
    }

    static func entry(_ form: Form, _ layout: Layout) -> [UInt8] {
        entry(form, layout.name, map: layout.map, size: layout.size, data: layout.data)
    }

    /// Every layout in `form`, ordinary files before, between, and after them, and a hard link to one.
    static func archive(_ form: Form, _ layouts: [Layout] = layouts) -> [UInt8] {
        var bytes = TarEdgeTests.entry("first", Array("first\n".utf8))
        for layout in layouts {
            bytes += entry(form, layout) + TarEdgeTests.entry("after-\(layout.name)", Array(layout.name.utf8))
        }
        return bytes + TarEdgeTests.entry("link", type: "1", link: "leading") + TarEdgeTests.end
    }

    static func expected(_ layouts: [Layout] = layouts) -> [String: [UInt8]] {
        var files = ["first": Array("first\n".utf8), "link": layouts[0].contents]
        for layout in layouts {
            files[layout.name] = layout.contents
            files["after-\(layout.name)"] = Array(layout.name.utf8)
        }
        return files
    }

    static func open(_ bytes: [UInt8], _ name: String = "sparse.tar", blockSize: Int = 1 << 20, in directory: TemporaryDirectory) throws -> StreamArchive {
        let file = directory.path(name)
        try Data(bytes).write(to: file)
        return try StreamArchive(path: FilePath(file.path(percentEncoded: false)), blockSize: blockSize)
    }

    /// Checks `out`'s files against ``expected(_:)``, and that they take no more space than their pieces.
    static func check(_ out: URL, _ label: String, _ layouts: [Layout] = layouts) throws {
        let expected = expected(layouts)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: out.path(percentEncoded: false)))
        #expect(names == Set(expected.keys), "\(label)")
        for (name, contents) in expected where names.contains(name) {
            let same = try [UInt8](Data(contentsOf: out.appending(path: name))) == contents
            #expect(same, "\(label): \(name)")
        }
        let link = TarEdgeTests.info(out.appending(path: "link")), file = TarEdgeTests.info(out.appending(path: "leading"))
        #expect(link.st_ino == file.st_ino || !TestDisk.current.has(.hardLinks), "\(label)")
        guard TestDisk.current.has(.sparseFiles) else { return }
        // (A few blocks for the pieces' ends: Disk's own tests count them exactly.)
        for layout in layouts {
            let taken = try #require(flushedByteCount(ofFileAt: out.appending(path: layout.name).path(percentEncoded: false)))
            #expect(taken <= layout.stored + 12_288 * (layout.regions.count + 1), "\(label): \(layout.name) takes \(taken)")
        }
    }

    // MARK: Reading

    /// Extracted, listed, verified, read, and read by location, the archive cut into blocks at every kind of place.
    @Test(arguments: Form.allCases, [1, 511, 512, 4_096, 1 << 20]) func everyFormIsTheFile(_ form: Form, _ blockSize: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        // In the smallest blocks, a few small files: a block is a task's turn.
        let layouts = blockSize < 512 ? Self.layouts.filter { $0.stored < 5_000 && $0.regions.count < 20 } : Self.layouts
        let archive = try Self.open(Self.archive(form, layouts), blockSize: blockSize, in: directory)
        defer { archive.close() }
        let expected = Self.expected(layouts)
        let label = "\(form), \(blockSize)"

        let progress = ExtractionProgress()
        var options = AEAExtractionOptions()
        options.disk.progress = progress
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let statistics = try await archive.extract(into: destination, options: options)
        try Self.check(directory.path("out"), label, layouts)
        #expect(statistics.unreleasedBuffers == 0, "\(label)")
        let sizes = expected.filter { $0.key != "link" }.mapValues(\.count)
        #expect(statistics.fileBytes == sizes.values.reduce(0, +), "\(label)")
        // The progress is of the bytes written.
        let written = layouts.reduce(6) { $0 + $1.stored + $1.name.utf8.count }
        #expect(progress.bytes == written && progress.expectedBytes == written && progress.fractionCompleted == 1, "\(label): \(progress.bytes) of \(written)")

        var listed: [String: Int] = [:]
        let listing = try await archive.forEachEntry { listed[$0.path] = $0.size }
        #expect(listed == sizes.merging(["link": 0]) { $1 }, "\(label)")
        #expect(listing.fileBytes == statistics.fileBytes, "\(label)")
        #expect(try await archive.verify().files == listing.files, "\(label)")

        let located = LocatedArchive.stream(archive)
        let ranges = [nil, 4_000..<300_050, 0..<1, 65_530..<65_540, 5_000..<5_000, 299_999..<Int.max]
        for range in blockSize < 512 ? ranges[..<2] : ranges[...] {
            let walked = try await located.walk(range: range)
            #expect(walked.order.count == sizes.count, "\(label)")
            for location in walked.order {
                let name = walked.paths[location]!, contents = expected[name]!
                let wanted = range.map { Array(contents[$0.clamped(to: 0..<max(contents.count, $0.lowerBound)).clamped(to: 0..<contents.count)]) } ?? contents
                let same = walked.bytes[location] == wanted
                #expect(same, "\(label): \(name), \(String(describing: range)): \(walked.bytes[location]!.count) bytes")
            }
            // Backwards: they come in archive order whatever's asked.
            let read = try await located.read(at: walked.order.reversed(), range: range).recorder
            #expect(read.order == walked.order && read.bytes == walked.bytes, "\(label), \(String(describing: range))")
        }
    }

    @Test(.systemTools("gzip"), arguments: Form.allCases) func compressed(_ form: Form) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        try Data(Self.archive(form)).write(to: directory.path("sparse.tar"))
        try ExternalTool.run(ExternalTool.systemTool("gzip")!, ["sparse.tar"], in: directory.url)
        let archive = try StreamArchive(path: directory.filePath("sparse.tar.gz"))
        defer { archive.close() }
        try await Self.check(TarEdgeTests.extract(archive, in: directory), "\(form)")
        let located = LocatedArchive.stream(archive)
        let walked = try await located.walk()
        let many = walked.order.last { walked.paths[$0] == "many" }, last = try #require(many)
        #expect(try await located.read(at: [last]).recorder.bytes == [last: Self.layouts.last!.contents])
    }

    /// Selected alone, and through a hard link whose file isn't selected (made from it in a second walk).
    @Test(arguments: Form.allCases) func selected(_ form: Form) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let archive = try Self.open(Self.archive(form), in: directory)
        defer { archive.close() }
        for (index, names) in [["leading"], ["link"], ["hole", "link", "after-hole"], ["trailing", "leading", "link"]].enumerated() {
            var options = AEAExtractionOptions()
            options.filter = RecordingFilter { path, _, _ in names.contains(path) }
            let progress = ExtractionProgress()
            options.disk.progress = progress
            let out = directory.path("out-\(index)")
            let destination = try Destination(directory.filePath("out-\(index)"))
            defer { destination.close() }
            try await archive.extract(into: destination, options: options)
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath: out.path(percentEncoded: false))) == Set(names), "\(names)")
            for name in names {
                let same = try [UInt8](Data(contentsOf: out.appending(path: name))) == Self.expected()[name]
                #expect(same, "\(form): \(name) of \(names)")
            }
            #expect(progress.fractionCompleted == 1 && progress.bytes == progress.expectedBytes, "\(form): \(names)")
        }
    }

    /// Attributes, a mode, and the time of a sparse file, from its records.
    @Test(arguments: Form.allCases) func metadata(_ form: Form) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let layout = Self.layouts[0]
        let bytes = Self.entry(
            form, "f", map: layout.map, size: layout.size, data: layout.data,
            records: [("mtime", Array("1000000000.25".utf8)), ("SCHILY.xattr.user.note", Array("kept".utf8))]
        )
        let archive = try Self.open(bytes + TarEdgeTests.end, in: directory)
        defer { archive.close() }
        let out = try await TarEdgeTests.extract(archive, in: directory)
        let info = TarEdgeTests.info(out.appending(path: "f"))
        #expect(info.st_mode & 0o777 == 0o644 && info.modificationTimespec.tv_sec == 1_000_000_000)
        #expect(TarEdgeTests.attribute(out.appending(path: "f"), "user.note") == TestDisk.current.kept("kept", .extendedAttributes))
        #expect(try [UInt8](Data(contentsOf: out.appending(path: "f"))) == layout.contents)
    }

    /// An entry whose size is in its pax records only (one past 8 GiB) is read by its location too.
    @Test func sizesInRecordsReadByLocation() async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let bytes = TarEdgeTests.entry("a", [1]) + TarEdgeTests.pax([("size", Array("700".utf8))]) + TarEdgeTests.header("b", size: 0)
            + TarEdgeTests.padded([UInt8](repeating: 9, count: 700)) + TarEdgeTests.entry("c", [2]) + TarEdgeTests.end
        let archive = try Self.open(bytes, in: directory)
        defer { archive.close() }
        let located = LocatedArchive.stream(archive)
        let walked = try await located.walk()
        #expect(walked.order.map { walked.bytes[$0]!.count } == [1, 700, 1])
        #expect(try await located.read(at: walked.order).recorder.bytes == walked.bytes)
    }

    // MARK: Hostile maps

    @Test(arguments: Form.allCases) func mapsThatLie(_ form: Form) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let data = [UInt8](repeating: 1, count: 1_024)
        let maps: [(String, [(offset: Int, count: Int)], Int)] = [
            ("overlap", [(0, 512), (511, 512)], 4_096), ("order", [(1_024, 512), (0, 512)], 4_096), ("past the end", [(0, 512), (4_000, 512)], 4_096),
            ("too few bytes", [(0, 512)], 4_096), ("too many bytes", [(0, 512), (1_024, 1_024)], 4_096), ("overflow", [(0, 512), (.max, 512)], .max),
            ("overflowing count", [(0, 512), (1_024, .max)], .max), ("an empty piece past the end", [(0, 1_024), (4_097, 0)], 4_096), ("no pieces", [], 4_096),
        ]
        for (name, map, size) in maps {
            let bytes = TarEdgeTests.entry("before", [1]) + Self.entry(form, "f", map: map, size: size, data: data) + TarEdgeTests.entry("after", [2]) + TarEdgeTests.end
            for blockSize in [700, 1 << 20] {
                let archive = try Self.open(bytes, blockSize: blockSize, in: directory)
                defer { archive.close() }
                try await Self.expectDamaged(archive, "\(form): \(name)", in: directory)
            }
        }
    }

    /// `f`, between `before` and `after`, can't be read, and they can: listed and verified, read, extracted going on after a
    /// failure, and not when the first stops it.
    static func expectDamaged(_ archive: StreamArchive, _ label: String, unsupported: Bool = false, in directory: TemporaryDirectory) async throws {
        func isExpected(_ error: AEAError?) -> Bool {
            switch error {
            case .invalidArchive: !unsupported
            case .unsupportedArchive: unsupported
            default: false
            }
        }
        var listed: [String] = []
        let statistics = try await archive.forEachEntry { listed.append($0.path) }
        #expect(listed == ["before", "f", "after"], "\(label)")
        #expect(statistics.damagedEntries.map(\.path) == ["f"] && isExpected(statistics.damagedEntries.first?.error), "\(label): \(statistics.damagedEntries)")
        #expect(archive.damagedEntries.isEmpty, "\(label)")

        let located = LocatedArchive.stream(archive)
        let walked = try await located.walk()
        #expect(walked.order.map { walked.bytes[$0]! } == [[1], [], [2]], "\(label)")
        #expect(walked.checks[walked.order[1]]?.hasPrefix("failed") == true, "\(label): \(walked.checks)")
        #expect(archive.damagedEntries.map(\.path) == ["f"], "\(label)")
        let read = try await located.read(at: walked.order).recorder
        #expect(read.bytes == walked.bytes && read.checks[walked.order[1]] == walked.checks[walked.order[1]], "\(label)")
        #expect(archive.damagedEntries.count == 1, "\(label)")

        let error = await #expect(throws: AEAError.self, "\(label)") { try await TarEdgeTests.extract(archive, in: directory) }
        #expect(isExpected(error), "\(label): \(String(describing: error))")
        let progress = ExtractionProgress()
        var options = AEAExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        options.disk.progress = progress
        let out = "out-\(UUID().uuidString)"
        let destination = try Destination(directory.filePath(out))
        defer { destination.close() }
        let extracted = try await archive.extract(into: destination, options: options)
        #expect(extracted.damagedEntries.map(\.path) == ["f"] && extracted.failures.isEmpty && extracted.entries == 3, "\(label)")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path(out).path(percentEncoded: false))) == ["before", "after"], "\(label)")
        #expect(progress.fractionCompleted == 1, "\(label)")
    }

    /// Records and maps that aren't what they should be: invalid, or for a newer form, unsupported.
    @Test func recordsThatLie() async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }
        let one = [("GNU.sparse.major", ascii("1")), ("GNU.sparse.minor", ascii("0")), ("GNU.sparse.name", ascii("f")), ("GNU.sparse.realsize", ascii("9000"))]
        func mapped(_ text: String, size: Int? = nil) -> [UInt8] {
            TarEdgeTests.pax(one) + TarEdgeTests.header("GNUSparseFile.0/f", size: size ?? TarEdgeTests.padded(ascii(text)).count) + TarEdgeTests.padded(ascii(text))
        }
        let nines = String(repeating: "9", count: 19)
        let archives: [(String, [UInt8], unsupported: Bool)] = [
            ("no size", TarEdgeTests.pax([("GNU.sparse.major", ascii("1"))]) + TarEdgeTests.entry("f", ascii("0\n")), false),
            ("newer", TarEdgeTests.pax([("GNU.sparse.major", ascii("2")), ("GNU.sparse.realsize", ascii("1"))]) + TarEdgeTests.entry("f", [1]), true),
            ("newer minor", TarEdgeTests.pax([("GNU.sparse.major", ascii("1")), ("GNU.sparse.minor", ascii("1")), ("GNU.sparse.realsize", ascii("1"))]) + TarEdgeTests.entry("f", [1]), true),
            ("not a number", TarEdgeTests.pax([("GNU.sparse.size", ascii("12x"))]) + TarEdgeTests.entry("f", [1]), false),
            ("nines", TarEdgeTests.pax([("GNU.sparse.size", ascii(nines))]) + TarEdgeTests.entry("f", [1]), false),
            ("negative", TarEdgeTests.pax([("GNU.sparse.size", ascii("-1"))]) + TarEdgeTests.entry("f", [1]), false),
            ("odd map", TarEdgeTests.pax([("GNU.sparse.size", ascii("10")), ("GNU.sparse.map", ascii("0,1,5"))]) + TarEdgeTests.entry("f", [1]), false),
            ("empty numbers", TarEdgeTests.pax([("GNU.sparse.size", ascii("10")), ("GNU.sparse.map", ascii("0,,1"))]) + TarEdgeTests.entry("f", [1]), false),
            ("two offsets", TarEdgeTests.pax([("GNU.sparse.offset", ascii("0")), ("GNU.sparse.offset", ascii("0"))]) + TarEdgeTests.entry("f", [1]), false),
            ("a count first", TarEdgeTests.pax([("GNU.sparse.numbytes", ascii("0"))]) + TarEdgeTests.entry("f", [1]), false),
            ("map: no digits", mapped("\n0\n"), false), ("map: letters", mapped("1\nx\n0\n"), false), ("map: nines", mapped("1\n\(nines)\n0\n"), false),
            ("map: no end", mapped(String(repeating: "1", count: 10) + "\n0\n"), false), ("map: more pieces than room", mapped("200\n0\n0\n"), false),
            ("map: cut", mapped("2\n0\n0\n" + String(repeating: "0", count: 506)), false), ("map: none", mapped("", size: 0), false),
        ]
        for (name, bytes, unsupported) in archives {
            let archive = try Self.open(
                TarEdgeTests.entry("before", [1]) + bytes + TarEdgeTests.entry("after", [2]) + TarEdgeTests.end, in: directory
            )
            defer { archive.close() }
            try await Self.expectDamaged(archive, name, unsupported: unsupported, in: directory)
        }
        // More pieces than are read, in a map long enough for them.
        let text = TarEdgeTests.padded(ascii("2097153\n") + [UInt8](repeating: 0x30, count: 8 << 20))
        let archive = try Self.open(
            TarEdgeTests.entry("before", [1]) + TarEdgeTests.pax(one) + TarEdgeTests.header("GNUSparseFile.0/f", size: text.count) + text
                + TarEdgeTests.entry("after", [2]) + TarEdgeTests.end, in: directory
        )
        defer { archive.close() }
        try await Self.expectDamaged(archive, "too many", unsupported: true, in: directory)
    }

    /// Cut anywhere, the archive fails or is what came before the cut: nothing traps, waits, or leaves a buffer held.
    @Test(arguments: Form.allCases) func truncatedAtEveryCut(_ form: Form) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let layout = Self.layouts[8]
        let full = Self.entry(form, layout)
        // From the entry's own header on: records with no entry after them are passed over, as in any tar.
        let records = form == .gnu ? 0 : 512 + (Int(String(decoding: full[124..<135], as: UTF8.self), radix: 8)! + 511) & ~511
        for cut in stride(from: records + 512, to: full.count, by: 61) {
            let archive = try Self.open(Array(full[..<cut]), blockSize: 1_000, in: directory)
            defer { archive.close() }
            await #expect(throws: AEAError.self, "\(form), \(cut)") { try await archive.verify() }
            await #expect(throws: AEAError.self, "\(form), \(cut)") { try await TarEdgeTests.extract(archive, in: directory) }
        }
    }

    /// Files of 8 EB (every bit a size has) with nothing in them cost nothing to list, verify, or read the end of; two are
    /// more than a count of bytes holds. Extracting one fails as the volume refuses it.
    @Test(arguments: Form.allCases) func aClaimOf8EB(_ form: Form) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let last = Int.max - 1
        let entry = { Self.entry(form, $0, map: [(last, 1)], size: .max, data: [7]) }
        let archive = try Self.open(entry("a") + entry("b") + TarEdgeTests.entry("c", [3]) + TarEdgeTests.end, in: directory)
        defer { archive.close() }
        var sizes: [Int] = []
        #expect(try await archive.forEachEntry { sizes.append($0.size) }.fileBytes == .max)
        #expect(sizes == [.max, .max, 1])
        #expect(try await archive.verify().files == 3)
        let located = LocatedArchive.stream(archive)
        let walked = try await located.walk(range: (last - 2)..<Int.max)
        #expect(walked.order.map { walked.bytes[$0]! } == [[0, 0, 7], [0, 0, 7], []])
        #expect(try await located.read(at: Array(walked.order.prefix(2)), range: (last - 2)..<Int.max).recorder.order.count == 2)
        #expect(try await located.walk(range: 5..<9).bytes[walked.order[0]] == [0, 0, 0, 0])

        var options = AEAExtractionOptions()
        options.disk.stopsOnFirstFailure = false
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        let statistics = try await archive.extract(into: destination, options: options)
        #expect(statistics.failures.map(\.tag) == [1, 2])
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path("out").path(percentEncoded: false)) == ["c"])
    }

    /// Reading all of such a file ends when it's cancelled, or when its reader has had enough.
    @Test func readingAHoleStops() async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let archive = try Self.open(Self.entry(.pax10, "a", map: [], size: .max, data: []) + TarEdgeTests.end, in: directory)
        defer { archive.close() }
        let recorder = LocatedRecorder()
        recorder.stopAfterPieces = 3
        #expect(try await archive.readContents(selecting: recorder.decide, begin: recorder.begin, piece: recorder.piece, end: recorder.end))
        #expect(recorder.checks.isEmpty)
        let task = Task {
            var pieces = 0
            _ = try await archive.readContents(
                selecting: { _, _ in .read }, begin: { _ in .continue },
                piece: { _ in
                    pieces += 1
                    // From inside the read: no wait for it to start.
                    if pieces == 2 { withUnsafeCurrentTask { unsafe $0?.cancel() } }
                    return pieces < 1_000 ? .continue : .stop
                }, end: { _, _ in .continue }
            )
        }
        let result = await task.result
        #expect(throws: AEAError.self) { try result.get() }
    }

    // MARK: The tools' own

    /// A tree of sparse files as `tar` archives it, extracted as it was.
    static func roundTrip(_ tool: String, _ arguments: [String]) async throws {
        let directory = try TemporaryDirectory(prefix: "SparseTarTests")
        defer { directory.remove() }
        let source = directory.path("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let holes = [
            Layout(name: "leading", regions: [20 << 20..<(20 << 20) + 5_000], size: (20 << 20) + 5_000),
            Layout(name: "trailing", regions: [0..<4_096], size: 40 << 20), Layout(name: "hole", regions: [], size: 17 << 20),
            Layout(name: "many", regions: (0..<30).map { ($0 * (17 << 20))..<($0 * (17 << 20) + 4_096) }, size: 510 << 20),
        ]
        for layout in holes {
            let descriptor = Foundation.open(source.appending(path: layout.name).path(percentEncoded: false), O_WRONLY | O_CREAT, 0o644)
            defer { close(descriptor) }
            #expect(ftruncate(descriptor, off_t(layout.size)) == 0)
            for region in layout.regions {
                let bytes = region.map(Layout.byte)
                #expect(pwrite(descriptor, bytes, bytes.count, off_t(region.lowerBound)) == bytes.count)
            }
        }
        #expect(link(source.appending(path: "many").path, source.appending(path: "same").path) == 0)
        try ExternalTool.run(tool, ["-c"] + arguments + ["-f", directory.path("tool.tar").path(percentEncoded: false), "-C", source.path(percentEncoded: false), "."])
        let archive = try StreamArchive(path: directory.filePath("tool.tar"))
        defer { archive.close() }
        // Sparse indeed: the archive isn't the files' size.
        #expect(archive.size < 1 << 20, "\(arguments): \(archive.size)")
        let progress = ExtractionProgress()
        var options = AEAExtractionOptions()
        options.disk.progress = progress
        let destination = try Destination(directory.filePath("out"))
        defer { destination.close() }
        try await archive.extract(into: destination, options: options)
        #expect(progress.fractionCompleted == 1 && progress.bytes < 1 << 20)
        try ExternalTool.run("/usr/bin/diff", ["-r", source.path(percentEncoded: false), directory.path("out").path(percentEncoded: false)])
        for layout in holes {
            let taken = try #require(flushedByteCount(ofFileAt: directory.path("out/\(layout.name)").path(percentEncoded: false)))
            #expect(taken <= 16_384 * (layout.regions.count + 1), "\(arguments): \(layout.name) takes \(taken)")
        }
        #expect(TarEdgeTests.info(directory.path("out/same")).st_ino == TarEdgeTests.info(directory.path("out/many")).st_ino)
    }

    @Test(.systemTools("tar"), .needs(.sparseFiles), .needs(.hardLinks)) func fromTheSystemsTar() async throws {
        // macOS's looks for holes unasked; Linux's is GNU's.
        #if canImport(Darwin)
        let arguments: [String] = []
        #else
        let arguments = ["-S"]
        #endif
        try await Self.roundTrip(ExternalTool.systemTool("tar")!, arguments)
    }

    static let gnuTar: String? = {
        #if canImport(Darwin)
        ["/opt/homebrew/bin/gtar", "/usr/local/bin/gtar"].first { FileManager.default.isExecutableFile(atPath: $0) }
        #else
        ExternalTool.systemTool("tar")
        #endif
    }()

    @Test(
        .enabled(if: SparseTarTests.gnuTar != nil, "GNU tar isn't installed (brew install gnu-tar)"), .needs(.sparseFiles), .needs(.hardLinks),
        arguments: [["--format=gnu"], ["--format=pax", "--sparse-version=0.0"], ["--format=pax", "--sparse-version=0.1"], ["--format=pax", "--sparse-version=1.0"]]
    ) func fromGNUTar(_ arguments: [String]) async throws {
        try await Self.roundTrip(Self.gnuTar!, ["-S"] + arguments)
    }
}

private extension TemporaryDirectory {
    /// `name` in the directory, as a `FilePath`.
    func filePath(_ name: String) -> FilePath { FilePath(path(name).path(percentEncoded: false)) }
}
