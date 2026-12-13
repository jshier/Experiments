import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeStuffIt
import System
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
            // Stored Deflate blocks after the window's parameter byte.
            var coded: [UInt8] = [15]
            var start = 0
            repeat {
                let end = min(raw.count, start + 65535)
                let count = UInt16(end - start)
                coded += [end == raw.count ? 1 : 0, UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8(~count >> 8)]
                coded += raw[start..<end]
                start = end
            } while start < raw.count
            writer.element(1, attributes: [(1, UInt64(100 + stream)), (5, UInt64(raw.count))], algorithms: [(2, 0), (1, 3)])
            writer.payload(coded, blockSize: 1 << 20, crc: CRC32.checksum(raw.span.bytes))
        }
        writer.element(0)
        writer.align()
        return writer.bytes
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
