import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import Synchronization
import Testing

@Suite(.diskLifetimes)
struct SolidStreamsTests {
    /// A StuffIt X archive of `streams` Deflate streams, each holding file `a<i>`'s byte, `padding` bytes no file owns,
    /// then file `b<i>`'s byte; files listed `a0`…, then `b0`…: every stream is needed by a file of the first half
    /// and released only by one of the second (an adversarial review's probe).
    static func interleaved(streams: Int, padding: Int) -> [UInt8] {
        var writer = StuffItXWriter()
        writer.element(7)
        writer.p2(0)
        writer.align()
        let ids = (0..<streams).map { UInt64(10 + $0) } + (0..<streams).map { UInt64(1000 + $0) }
        for id in ids {
            writer.element(2, attributes: [(1, id), (2, 0)])
            writer.align()
        }
        for stream in 0..<streams {
            // Data forks of a<i> (1 byte), padding (kind 2: no file), b<i> (1 byte).
            for (index, (object, kind, length)) in [(UInt64(10 + stream), 0, 1), (0, 2, padding), (UInt64(1000 + stream), 0, 1)].enumerated() {
                writer.element(3, attributes: [(2, object), (3, UInt64(100 + stream)), (4, UInt64(index)), (5, UInt64(length))])
                writer.p2(UInt64(kind))
                writer.align()
            }
        }
        var catalog = StuffItXWriter()
        catalog.bytes = []
        for name in (0..<streams).map({ "a\($0)" }) + (0..<streams).map({ "b\($0)" }) {
            catalog.p2(1)
            catalog.p2(UInt64(name.utf8.count))
            catalog.raw(Array(name.utf8))
            catalog.p2(0)
            catalog.align()
        }
        writer.element(5, attributes: [(5, UInt64(catalog.bytes.count))])
        writer.payload(catalog.bytes, crc: nil)
        for stream in 0..<streams {
            let raw = [UInt8(stream)] + [UInt8](repeating: 0x5A, count: padding) + [UInt8(100 + stream)]
            writer.element(1, attributes: [(1, UInt64(100 + stream)), (5, UInt64(raw.count))], algorithms: [(2, 0), (1, 3)])
            writer.payload(storedDeflate(raw), blockSize: 1 << 20, crc: CRC32.checksum(raw.span.bytes))
        }
        writer.element(0)
        writer.align()
        return writer.bytes
    }

    /// `raw` as stored Deflate blocks after the window's parameter byte.
    static func storedDeflate(_ raw: [UInt8]) -> [UInt8] {
        var coded: [UInt8] = [15]
        var start = 0
        repeat {
            let end = min(raw.count, start + 65535)
            let count = UInt16(end - start)
            coded += [end == raw.count ? 1 : 0, UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8(~count >> 8)]
            coded += raw[start..<end]
            start = end
        } while start < raw.count
        return coded
    }

    /// A StuffIt X archive of one Deflate stream holding the data forks of files `f0`…, `length` bytes each (file `i`'s
    /// bytes are all `i`), listed in stream order.
    static func oneStream(files: Int, length: Int) -> [UInt8] {
        var writer = StuffItXWriter()
        writer.element(7)
        writer.p2(0)
        writer.align()
        for file in 0..<files {
            writer.element(2, attributes: [(1, UInt64(10 + file)), (2, 0)])
            writer.align()
        }
        for file in 0..<files {
            writer.element(3, attributes: [(2, UInt64(10 + file)), (3, 100), (4, UInt64(file)), (5, UInt64(length))])
            writer.p2(0)
            writer.align()
        }
        var catalog = StuffItXWriter()
        catalog.bytes = []
        for file in 0..<files {
            catalog.p2(1)
            catalog.p2(UInt64("f\(file)".utf8.count))
            catalog.raw(Array("f\(file)".utf8))
            catalog.p2(0)
            catalog.align()
        }
        writer.element(5, attributes: [(5, UInt64(catalog.bytes.count))])
        writer.payload(catalog.bytes, crc: nil)
        let raw = (0..<files).flatMap { [UInt8](repeating: UInt8($0), count: length) }
        writer.element(1, attributes: [(1, 100), (5, UInt64(raw.count))], algorithms: [(2, 0), (1, 3)])
        writer.payload(storedDeflate(raw), blockSize: 1 << 20, crc: CRC32.checksum(raw.span.bytes))
        writer.element(0)
        writer.align()
        return writer.bytes
    }

    /// A subset's stream counts only its selected files as users: of `f0`…`f4` in one stream, with `f0` and `f2` selected,
    /// the stream is held from `f0`'s decode and released with `f2`, its last selected file, in the middle of the stream
    /// (counting every file, it would wait for `f3` and `f4`, which a subset extraction never releases). One selected file
    /// doesn't share the stream.
    @Test func subsetStreamReleasedWithLastSelectedFile() async throws {
        try await withArchive(Self.oneStream(files: 5, length: 1000)) { archive in
            let files = archive.entries.filter { $0.kind == .file }
            #expect(files.map(\.path) == (0..<5).map { "f\($0)" })
            let solid = SolidStreams(archive: archive, subset: EntrySubset(selected: [files[0].index, files[2].index]))
            var reader = ForkReader()
            let fork = try #require(files[0].dataFork)
            #expect(solid.isShared(fork))
            let decoded = await solid.decoded(for: fork, in: archive, reader: &reader, password: nil)
            #expect(decoded?.count == 5000 && decoded?.error == nil)
            #expect(solid.heldStreams == 1)
            solid.release((files[0].resourceFork, files[0].dataFork))
            #expect(solid.heldStreams == 1)
            solid.release((files[2].resourceFork, files[2].dataFork))
            #expect(solid.heldStreams == 0)

            let alone = SolidStreams(archive: archive, subset: EntrySubset(selected: [files[3].index]))
            #expect(try !alone.isShared(#require(files[3].dataFork)))
        }
    }

    /// A subset extraction whose stream's last selected file is in the middle of the stream ends with no stream held
    /// (the source, and its ``SolidStreams``, would otherwise keep the stream until it's freed), every selected file
    /// whole and no other made.
    @Test(arguments: [[0, 2], [1, 2], [0, 1, 3]]) func subsetExtractionHoldsNoStream(_ selected: [Int]) async throws {
        try await withArchive(Self.oneStream(files: 5, length: 1000)) { archive in
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let out = directory.url.appending(path: "out")
            let observed = Observed()
            var options = StuffItExtractionOptions()
            options.disk.writers = 4
            options.subset = EntrySubset(selected: selected.map { archive.entries.filter { $0.kind == .file }[$0].index })
            options.observesSolidStreams = { solid in observed.solid.withLock { $0 = solid } }
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty)
            let solid = try #require(observed.solid.withLock { $0 })
            #expect(solid.heldStreams == 0)
            #expect(solid.peakHeld == 5000)
            let tree = try readTree(out, including: [.contents])
            #expect(Set(tree.keys) == Set(selected.map { "f\($0)" }))
            for file in selected {
                #expect(tree["f\(file)"]?.contents == [UInt8](repeating: UInt8(file), count: 1000))
            }
        }
    }

    /// What an extraction's ``StuffItExtractionOptions/observesSolidStreams`` gave.
    final class Observed: Sendable {
        let solid = Mutex<SolidStreams?>(nil)
    }

    /// Streams decoded for sharing stay within the budget: of 8 streams of 1 MiB, each needed before any is released,
    /// 2 fit in 2.5 MiB and the rest decode alone (`nil`); released, their memory serves the next.
    @Test func heldWithinBudget() async throws {
        let padding = 1 << 20, budget = 5 << 19
        try await withArchive(Self.interleaved(streams: 8, padding: padding)) { archive in
            let solid = SolidStreams(archive: archive, maximumHeld: budget)
            var reader = ForkReader()
            let files = archive.entries.filter { $0.kind == .file }
            #expect(files.map(\.path) == (0..<8).map { "a\($0)" } + (0..<8).map { "b\($0)" })
            var shared: [Int] = []
            for (index, entry) in files.prefix(8).enumerated() {
                let fork = try #require(entry.dataFork)
                #expect(solid.isShared(fork))
                guard let decoded = await solid.decoded(for: fork, in: archive, reader: &reader, password: nil) else { continue }
                shared.append(index)
                #expect(decoded.error == nil && decoded.count == padding + 2)
                // Unsafe: the stream's first byte (a<i>'s). Safe: `count` bytes were decoded; held until the file's release.
                #expect(unsafe decoded.base?.load(as: UInt8.self) == UInt8(index))
            }
            #expect(shared == [0, 1])
            #expect(solid.peakHeld <= budget)
            // Each a<i> released, then b0's: stream 0 freed, room for stream 2.
            for entry in files.prefix(8) {
                solid.release((entry.resourceFork, entry.dataFork))
            }
            solid.release((files[8].resourceFork, files[8].dataFork))
            let fork = try #require(files[10].dataFork)
            let decoded = await solid.decoded(for: fork, in: archive, reader: &reader, password: nil)
            #expect(decoded?.count == padding + 2)
            #expect(solid.peakHeld <= budget)
        }
    }

    /// Extraction of the same archive (shared streams within the default budget, 4 writers) gives every file its byte.
    @Test func interleavedExtraction() async throws {
        try await withArchive(Self.interleaved(streams: 8, padding: 1 << 16)) { archive in
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let out = directory.url.appending(path: "out")
            var options = StuffItExtractionOptions()
            options.disk.writers = 4
            let summary = try await archive.extract(to: FilePath(out.path(percentEncoded: false)), options: options)
            #expect(summary.failures.isEmpty)
            let tree = try readTree(out, including: [.contents])
            for stream in 0..<8 {
                #expect(tree["a\(stream)"]?.contents == [UInt8(stream)])
                #expect(tree["b\(stream)"]?.contents == [UInt8(100 + stream)])
            }
        }
    }
}
