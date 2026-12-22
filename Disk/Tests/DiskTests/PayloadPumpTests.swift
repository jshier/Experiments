import Bytes
import BytesAsync
import BytesCompression
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import Testing

/// Payloads read a piece at a time: stored, decoded inline, and decoded beside the body; wrong sizes, cut and invalid
/// streams, a body that throws, and cancellation.
@Suite(.diskLifetimes) struct PayloadPumpTests {
    enum Failure: Error, Equatable {
        case payload(PayloadError)
        case body(Int)
    }

    /// Chunks of 32 KiB, and contents from 128 KiB on decoded beside the body.
    static func pump() -> PayloadPump { PayloadPump(overlapThreshold: 128 << 10, chunkSize: 32 << 10) }

    struct Fixture {
        let directory: TemporaryDirectory
        let file: MappedFile
        let payload: Payload
        let contents: [UInt8]
    }

    /// A file of 100 other bytes, the payload, and 50 more.
    static func fixture(_ contents: [UInt8], stored: Bool = false, size: Int? = nil) throws -> Fixture {
        var packed = contents
        if !stored {
            var compressor = try Compressor(for: .deflate(.raw))
            packed = try compressor.compressAll(contents.span.bytes)
        }
        let directory = try TemporaryDirectory()
        let url = directory.url.appending(path: "archive")
        try Data([UInt8](repeating: 1, count: 100) + packed + [UInt8](repeating: 2, count: 50)).write(to: url)
        let payload = Payload(range: 100..<(100 + packed.count), format: stored ? nil : .deflate(.raw), size: size ?? contents.count)
        return try Fixture(directory: directory, file: MappedFile(path: directory.filePath("archive")), payload: payload, contents: contents)
    }

    static func read(_ fixture: Fixture, _ payload: Payload? = nil, overlaps: Bool = true, with pump: PayloadPump) async throws(Failure) -> ([UInt8], UInt32, pieces: Int) {
        var bytes: [UInt8] = []
        var pieces = 0
        let crc = try await pump.pump(payload ?? fixture.payload, of: fixture.file, checksum: CRC32.self, overlaps: overlaps, failure: { .payload($0) }) {
            (piece: RawSpan) async throws(Failure) in
            piece.withUnsafeBytes { bytes.append(contentsOf: $0) }
            pieces += 1
        }
        return (bytes, crc, pieces)
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [0, 1, 5000, 70_000, 200_017], [false, true])
    func contents(_ count: Int, stored: Bool) async throws {
        let fixture = try Self.fixture(testBytes(count, seed: UInt64(count), compressible: true), stored: stored)
        defer { fixture.directory.remove() }
        // One pump for every payload, large ones after small.
        let pump = Self.pump()
        for overlaps in [true, false] {
            let (bytes, crc, pieces) = try await Self.read(fixture, overlaps: overlaps, with: pump)
            #expect(bytes == fixture.contents)
            #expect(crc == CRC32.checksum(fixture.contents.span.bytes))
            #expect(pieces == (count == 0 ? 0 : pieces) && pieces <= count >> 15 + 1)
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [3000, 200_000], [false, true])
    func wrongSizes(_ count: Int, stored: Bool) async throws {
        let contents = testBytes(count, seed: 9, compressible: true)
        let pump = Self.pump()
        for size in [count - 1, count + 1] {
            let fixture = try Self.fixture(contents, stored: stored, size: size)
            defer { fixture.directory.remove() }
            await #expect { _ = try await Self.read(fixture, with: pump) } throws: { error in
                switch error as? Failure {
                case let .payload(.size(expected, actual)): expected == size && (stored ? actual == count : actual != size)
                // A payload decoded whole is checked by its decoder.
                case .payload(.decoding(.mismatch)), .payload(.decoding(.insufficientCapacity)): !stored
                default: false
                }
            }
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [3000, 200_000])
    func damage(_ count: Int) async throws {
        let fixture = try Self.fixture(testBytes(count, seed: 4, compressible: true))
        defer { fixture.directory.remove() }
        let pump = Self.pump()
        var cut = fixture.payload
        cut.range = cut.range.lowerBound..<(cut.range.upperBound - 20)
        await #expect(throws: Failure.payload(.truncated)) { _ = try await Self.read(fixture, cut, with: pump) }
        var outside = fixture.payload
        outside.range = 100..<(fixture.file.count + 1)
        await #expect(throws: Failure.payload(.truncated)) { _ = try await Self.read(fixture, outside, with: pump) }
        var invalid = fixture.payload
        invalid.range = 0..<50 // Bytes of 1: a stored block whose length doesn't check.
        await #expect(throws: Failure.self) { _ = try await Self.read(fixture, invalid, with: pump) }
        // Nothing of the failures stays.
        #expect(try await Self.read(fixture, with: pump).0 == fixture.contents)
    }

    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [(3000, 1), (200_000, 1), (200_000, 3)])
    func bodyThrows(_ count: Int, at piece: Int) async throws {
        let fixture = try Self.fixture(testBytes(count, seed: 6, compressible: true))
        defer { fixture.directory.remove() }
        let pump = Self.pump()
        var pieces = 0
        await #expect(throws: Failure.body(piece)) {
            _ = try await pump.pump(fixture.payload, of: fixture.file, checksum: CRC32.self, failure: { Failure.payload($0) }) { (_: RawSpan) async throws(Failure) in
                pieces += 1
                if pieces == piece { throw .body(pieces) }
            }
        }
        #expect(pieces == piece)
        #expect(try await Self.read(fixture, with: pump).0 == fixture.contents)
    }

    /// Cancelled by the body after its first piece: no more pieces come, inline or beside.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [true, false])
    func cancellation(overlaps: Bool) async throws {
        let fixture = try Self.fixture(testBytes(300_000, seed: 7, compressible: true))
        defer { fixture.directory.remove() }
        let file = fixture.file, payload = fixture.payload
        let task = Task(executorPreference: OwnThreads.executor) { () async -> (Failure?, Int) in
            var pieces = 0
            do throws(Failure) {
                _ = try await Self.pump().pump(payload, of: file, checksum: CRC32.self, overlaps: overlaps, failure: { Failure.payload($0) }) {
                    (_: RawSpan) async throws(Failure) in
                    pieces += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return (nil, pieces)
            } catch {
                return (error, pieces)
            }
        }
        let (error, pieces) = await task.value
        #expect(error == .payload(.cancelled))
        // Beside the body, the chunk being decoded when it was cancelled may still arrive.
        #expect(pieces <= (overlaps ? 3 : 1))
    }
}
