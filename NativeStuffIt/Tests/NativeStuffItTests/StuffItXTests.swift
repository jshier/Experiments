import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeStuffIt
import Testing

/// Writes StuffIt X archives as `XADStuffItXParser` reads them: elements of P2 integers, bits least significant first.
struct StuffItXWriter {
    var bytes: [UInt8] = Array("StuffIt!".utf8)
    var current: UInt8 = 0
    var used = 0

    mutating func bit(_ value: Bool) {
        if value { current |= 1 << UInt8(used) }
        used += 1
        if used == 8 { align() }
    }

    /// Ends the partial byte.
    mutating func align() {
        guard used > 0 else { return }
        bytes.append(current)
        current = 0
        used = 0
    }

    /// `value + 1`'s count of 1 bits as that many 1s less one and a 0, then its bits to its highest 1.
    mutating func p2(_ value: UInt64) {
        let stored = value + 1
        for _ in 1..<stored.nonzeroBitCount {
            bit(true)
        }
        bit(false)
        for place in 0..<(64 - stored.leadingZeroBitCount) {
            bit(stored >> UInt64(place) & 1 == 1)
        }
    }

    mutating func raw(_ data: [UInt8]) {
        align()
        bytes.append(contentsOf: data)
    }

    /// An integer as `XADStuffItXParser`'s `ReadSitxUInt64` reads it: bytes most significant first, 8 bits each.
    mutating func integer(_ value: UInt64, bytes count: Int) {
        for index in (0..<count).reversed() {
            let byte = UInt8(truncatingIfNeeded: value >> UInt64(8 * index))
            for place in 0..<8 {
                bit(byte >> UInt8(place) & 1 == 1)
            }
        }
    }

    /// An element's header: type, attributes, algorithms.
    mutating func element(_ type: UInt64, attributes: [(UInt64, UInt64)] = [], algorithms: [(UInt64, UInt64)] = []) {
        bit(false)
        p2(type)
        for (key, value) in attributes {
            p2(key)
            p2(value)
        }
        p2(0)
        for (key, value) in algorithms {
            p2(key)
            p2(value)
            if key == 4 { p2(0) }
        }
        p2(0)
    }

    /// A data or catalog element's payload: blocks of `blockSize`, then the CRC-32 if any.
    mutating func payload(_ data: [UInt8], blockSize: Int = 7, crc: UInt32?) {
        align()
        var start = 0
        while start < data.count {
            let end = min(data.count, start + blockSize)
            p2(UInt64(end - start))
            raw(Array(data[start..<end]))
            start = end
        }
        p2(0)
        align()
        if let crc {
            p2(4)
            raw([UInt8(crc >> 24), UInt8(truncatingIfNeeded: crc >> 16), UInt8(truncatingIfNeeded: crc >> 8), UInt8(truncatingIfNeeded: crc)])
        }
        p2(0)
        align()
    }

    struct Object {
        var id: UInt64
        var parent: UInt64
        var isFolder = false
        var name: String
        var modified: UInt64 = 0
        var finder: (type: UInt32, creator: UInt32, flags: UInt16)?
    }

    struct Fork {
        var object: UInt64
        var kind: UInt64 = 0
        var index: UInt64
        var length: UInt64
    }

    /// Objects, their forks in one stream (id 100: stored, or `coded` with `algorithm`), a stored catalog; the stream's
    /// CRC unless `crc` replaces it. The stream's bytes are in blocks of `blockSize` (small ones put a coded unit across
    /// two blocks: the readers' straddle path).
    static func archive(
        _ objects: [Object], forks: [Fork], stream: [UInt8], crc: UInt32? = nil, catalogAlgorithm: UInt64? = nil,
        coded: (algorithm: UInt64, bytes: [UInt8])? = nil, blockSize: Int = 7
    ) -> [UInt8] {
        var writer = StuffItXWriter()
        writer.element(7)
        writer.p2(0)
        writer.align()
        for object in objects {
            writer.element(object.isFolder ? 4 : 2, attributes: [(1, object.id), (2, object.parent)])
            writer.align()
        }
        for fork in forks {
            writer.element(3, attributes: [(2, fork.object), (3, 100), (4, fork.index), (5, fork.length)])
            writer.p2(fork.kind)
            writer.align()
        }
        var catalog = StuffItXWriter()
        catalog.bytes = []
        for object in objects {
            catalog.p2(1)
            catalog.p2(UInt64(object.name.utf8.count))
            catalog.raw(Array(object.name.utf8))
            if object.modified != 0 {
                catalog.p2(2)
                catalog.integer(object.modified, bytes: 8)
            }
            if let finder = object.finder {
                catalog.p2(4)
                catalog.integer(UInt64(finder.type) << 32 | UInt64(finder.creator), bytes: 8)
                catalog.integer(UInt64(finder.flags), bytes: 2)
                for _ in 0..<22 {
                    catalog.integer(0, bytes: 1)
                }
            }
            catalog.p2(0)
            catalog.align()
        }
        writer.element(5, attributes: [(5, UInt64(catalog.bytes.count))], algorithms: catalogAlgorithm.map { [(UInt64(1), $0)] } ?? [])
        writer.payload(catalog.bytes, crc: nil)
        writer.element(1, attributes: [(1, 100), (5, UInt64(stream.count))], algorithms: [(2, 0)] + (coded.map { [(UInt64(1), $0.algorithm)] } ?? []))
        writer.payload(coded?.bytes ?? stream, blockSize: blockSize, crc: crc ?? CRC32.checksum(stream.span.bytes))
        writer.element(0)
        writer.align()
        return writer.bytes
    }
}

@Suite(.diskLifetimes) struct StuffItXTests {
    static let objects = [
        StuffItXWriter.Object(id: 1, parent: 0, isFolder: true, name: "F"),
        StuffItXWriter.Object(id: 2, parent: 1, name: "a", modified: 133_000_000_000_000_000, finder: (0x5445_5854, 0x7474_7874, 0x0100)),
        StuffItXWriter.Object(id: 3, parent: 0, name: "b"),
    ]
    // a's data, a's resource fork, b's data: one solid stream.
    static let forks = [
        StuffItXWriter.Fork(object: 2, index: 0, length: 5), StuffItXWriter.Fork(object: 2, kind: 1, index: 1, length: 4),
        StuffItXWriter.Fork(object: 3, index: 2, length: 5),
    ]
    static let stream = Array("hellorsrcworld".utf8)

    @Test func tree() async throws {
        let bytes = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream)
        try await withArchive(bytes) { archive in
            #expect(archive.format == .stuffItX)
            let entries = archive.entries
            #expect(entries.map(\.path) == ["F", "F/a", "b"])
            let data = try await archive.contents(of: entries[1])
            let resource = try await archive.contents(of: entries[1], fork: .resource)
            let other = try await archive.contents(of: entries[2])
            #expect(data == Array("hello".utf8) && resource == Array("rsrc".utf8) && other == Array("world".utf8))
            let info = entries[1].finderInfo
            #expect(info.type.rawValue == 0x5445_5854 && info.creator.rawValue == 0x7474_7874 && info.flags == 0x0100)
            #expect(entries[1].modificationTime == Timestamp(seconds: 133_000_000_000_000_000 / 10_000_000 - 11_644_473_600, nanoseconds: 0))
            #expect(entries[2].modificationTime == nil)
            let failures = try await archive.verify()
            #expect(failures.isEmpty)
        }
    }

    @Test func extract() async throws {
        let bytes = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream)
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try await withArchive(bytes) { archive in
            let output = FilePath(directory.url.appending(path: "out").path(percentEncoded: false))
            let summary = try await archive.extract(to: output)
            #expect(summary.failures.isEmpty)
            #expect(try Data(contentsOf: directory.url.appending(path: "out/F/a")) == Data("hello".utf8))
            #expect(try Data(contentsOf: directory.url.appending(path: "out/b")) == Data("world".utf8))
        }
    }

    /// Two files naming one fork: both get its bytes.
    @Test func copies() async throws {
        let objects = [StuffItXWriter.Object(id: 1, parent: 0, name: "one"), StuffItXWriter.Object(id: 2, parent: 0, name: "two")]
        let forks = [StuffItXWriter.Fork(object: 1, index: 0, length: 4), StuffItXWriter.Fork(object: 2, index: 0, length: 4)]
        try await withArchive(StuffItXWriter.archive(objects, forks: forks, stream: Array("same".utf8))) { archive in
            for entry in archive.entries {
                let bytes = try await archive.contents(of: entry)
                #expect(bytes == Array("same".utf8))
            }
        }
    }

    /// StuffIt X's Deflate: its window byte (15), then a Deflate stream (stored blocks, which have no table counts to
    /// differ from standard Deflate in), spread over 7-byte blocks so units cross them.
    @Test func deflate() async throws {
        var coded: [UInt8] = [15]
        // Two stored blocks: 9 bytes, then the last 5.
        for (range, isLast) in [(0..<9, false), (9..<14, true)] {
            let count = UInt16(range.count)
            coded += [isLast ? 1 : 0, UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8(~count >> 8)]
            coded += Self.stream[range]
        }
        let bytes = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, coded: (3, coded))
        try await withArchive(bytes) { archive in
            let entries = archive.entries
            #expect(entries[1].dataFork?.method == .deflateX)
            let data = try await archive.contents(of: entries[1])
            let resource = try await archive.contents(of: entries[1], fork: .resource)
            let other = try await archive.contents(of: entries[2])
            #expect(data == Array("hello".utf8) && resource == Array("rsrc".utf8) && other == Array("world".utf8))
            let failures = try await archive.verify()
            #expect(failures.isEmpty)
        }
        // A window other than 15 (StuffIt writes no other).
        var window = coded
        window[0] = 14
        let other = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, coded: (3, window))
        try await withArchive(other) { archive in
            await #expect(throws: StuffItError.unsupportedMethod(.deflateX, "b")) { _ = try await archive.contents(of: archive.entries[2]) }
        }
        // Cut inside its last block.
        let cut = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, coded: (3, Array(coded.dropLast(2))))
        try await withArchive(cut) { archive in
            await #expect(throws: StuffItError.truncated("the data of 'b'")) { _ = try await archive.contents(of: archive.entries[2]) }
        }
    }

    /// StuffIt X's "obscured" streams: 2 bytes, a key byte, then the stored bytes under RC4 with that key.
    @Test func obscured() async throws {
        let key: UInt8 = 0xA7
        // RC4 written out here, apart from the package's.
        var state = Array(0...255).map(UInt8.init)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(state[i]) + Int(key)) & 0xFF
            state.swapAt(i, j)
        }
        var i = 0
        j = 0
        var coded: [UInt8] = [0x12, 0x34, key]
        for byte in Self.stream {
            i = (i + 1) & 0xFF
            j = (j + Int(state[i])) & 0xFF
            state.swapAt(i, j)
            coded.append(byte ^ state[(Int(state[i]) + Int(state[j])) & 0xFF])
        }
        let bytes = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, coded: (5, coded))
        try await withArchive(bytes) { archive in
            let entries = archive.entries
            let resource = try await archive.contents(of: entries[1], fork: .resource)
            #expect(resource == Array("rsrc".utf8))
            let other = try await archive.contents(of: entries[2])
            #expect(other == Array("world".utf8))
            let failures = try await archive.verify()
            #expect(failures.isEmpty)
        }
    }

    /// A file whose Finder information says `slnkrhap`: a symbolic link to its data fork.
    @Test func link() async throws {
        let objects = [
            StuffItXWriter.Object(id: 1, parent: 0, name: "target"),
            StuffItXWriter.Object(id: 2, parent: 0, name: "link", finder: (0x736C_6E6B, 0x7268_6170, 0)),
        ]
        let forks = [StuffItXWriter.Fork(object: 1, index: 0, length: 5), StuffItXWriter.Fork(object: 2, index: 1, length: 6)]
        let bytes = StuffItXWriter.archive(objects, forks: forks, stream: Array("hellotarget".utf8))
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try await withArchive(bytes) { archive in
            #expect(archive.entries.map(\.kind) == [.file, .symbolicLink])
            let output = FilePath(directory.url.appending(path: "out").path(percentEncoded: false))
            let summary = try await archive.extract(to: output)
            #expect(summary.failures.isEmpty)
            let link = directory.url.appending(path: "out/link").path(percentEncoded: false)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "target")
            #expect(try Data(contentsOf: URL(fileURLWithPath: link)) == Data("hello".utf8))
        }
    }

    @Test func damage() async throws {
        // The stream's CRC: the fork that ends the stream fails; one before it isn't checked (as unar reads them).
        let wrong = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, crc: 0x1234_5678)
        try await withArchive(wrong) { archive in
            let failures = try await archive.verify()
            #expect(failures.map(\.path) == ["b"])
            #expect(failures.first?.error == .crcMismatch("b", expected: 0x1234_5678, actual: CRC32.checksum(Self.stream.span.bytes)))
        }
        // A catalog compressed with an algorithm StuffIt X doesn't have; a Brimstone catalog that isn't one (its
        // parameter bytes, the catalog's first, ask for an order past 64).
        let unknown = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, catalogAlgorithm: 9)
        await #expect(throws: StuffItError.unsupportedFormat("StuffIt X")) { _ = try await withArchive(unknown) { $0.entries.count } }
        let brimstone = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream, catalogAlgorithm: 0)
        await #expect(throws: StuffItError.decoding(.invalidValue, "the StuffIt X catalog")) { _ = try await withArchive(brimstone) { $0.entries.count } }
        // A fork index past the forks declared.
        let index = StuffItXWriter.archive(Self.objects, forks: [StuffItXWriter.Fork(object: 2, index: 5, length: 5)], stream: Self.stream)
        await #expect(throws: StuffItError.invalidHeader("a StuffIt X fork's index or length")) { _ = try await withArchive(index) { $0.entries.count } }
        // A stream missing one of its forks (three declared, the second slot empty).
        let gap = StuffItXWriter.archive(
            Self.objects,
            forks: [
                StuffItXWriter.Fork(object: 2, index: 0, length: 5), StuffItXWriter.Fork(object: 3, index: 0, length: 5),
                StuffItXWriter.Fork(object: 3, index: 2, length: 5),
            ],
            stream: Self.stream
        )
        await #expect(throws: StuffItError.invalidHeader("a StuffIt X stream without one of its forks")) {
            _ = try await withArchive(gap) { $0.entries.count }
        }
        // Cut everywhere: an error or the entries, never a trap.
        let good = StuffItXWriter.archive(Self.objects, forks: Self.forks, stream: Self.stream)
        for cut in 0..<good.count {
            _ = try? await withArchive(Array(good[..<cut])) { archive in
                _ = try? await archive.verify()
                return archive.entries.count
            }
        }
    }
}

extension StuffItXWriter {
    /// `stream` as StuffIt X's Deflate codes it: the window byte (15), then stored Deflate blocks of at most 9 bytes.
    static func deflateCoded(_ stream: [UInt8]) -> [UInt8] {
        var coded: [UInt8] = [15]
        var start = 0
        repeat {
            let end = min(stream.count, start + 9)
            let count = UInt16(end - start)
            coded += [end == stream.count ? 1 : 0, UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8(~count >> 8)]
            coded += stream[start..<end]
            start = end
        } while start < stream.count
        return coded
    }

    /// `stream` "obscured": 2 bytes, the key byte, then the bytes under RC4 with that key (written out here, apart
    /// from the package's).
    static func obscuredCoded(_ stream: [UInt8], key: UInt8) -> [UInt8] {
        var state = Array(0...255).map(UInt8.init)
        var j = 0
        for i in 0..<256 {
            j = (j + Int(state[i]) + Int(key)) & 0xFF
            state.swapAt(i, j)
        }
        var i = 0
        j = 0
        var coded: [UInt8] = [0x12, 0x34, key]
        for byte in stream {
            i = (i + 1) & 0xFF
            j = (j + Int(state[i])) & 0xFF
            state.swapAt(i, j)
            coded.append(byte ^ state[(Int(state[i]) + Int(state[j])) & 0xFF])
        }
        return coded
    }
}
