import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// StuffIt X's Darkhorse (`StuffItDarkhorseDecoder`, LZSS with a range coder) memory to memory: the stuffit-samples set's
// only Darkhorse stream, DictionaryViewer's resource fork (794,272 bytes packed, 922,946 decoded; M68k-preprocessed,
// which isn't undone here), a decoder made once and reused, into a 64 KiB output buffer that's overwritten. Setup checks
// the output's resource fork structure (the CRC-32 covers the bytes after preprocessing is undone).

final class StuffItDarkhorseFixture {
    static let file = "archive.org-macgarden-sitx/DictionaryViewer20160428.sitx"

    let packed: [UInt8]
    let decodedSize: Int
    var decoder = StuffItDarkhorseDecoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 64)

    init?() {
        let url = TestData.directory(set: "stuffit-samples").appending(path: Self.file)
        guard let data = try? Data(contentsOf: url), let streams = StuffItXTestStream.streams([UInt8](data)),
              let stream = streams.first(where: { $0.compression == 2 }), let size = stream.size else {
            return nil
        }
        packed = stream.packed
        decodedSize = size
    }

    deinit { output.deallocate() }

    /// Decodes the stream; returns the bytes decoded.
    @inline(__always)
    func decode() -> Int {
        decoder.reset(decodedSize: decodedSize)
        let packed = packed
        var produced = 0
        var offset = 0
        var status = TransformStatus.needsInput
        while status != .finished {
            var span = OutputRawSpan(buffer: output, initializedCount: 0)
            let progress = packed.span.bytes.extracting(offset...).withUnsafeBytes { input in
                try! decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
            }
            status = progress.status
            produced &+= span.finalize(for: output)
            offset &+= progress.consumed
        }
        return produced
    }

    /// The output is a resource fork: its header's data and map account for every byte, and the map repeats it.
    func decodesCorrectly() -> Bool {
        decoder.reset(decodedSize: decodedSize)
        let packed = packed
        var bytes: [UInt8] = []
        var offset = 0
        var status = TransformStatus.needsInput
        while status != .finished {
            var span = OutputRawSpan(buffer: output, initializedCount: 0)
            // A failure traps: setup's check, before anything is measured.
            let progress = packed.span.bytes.extracting(offset...).withUnsafeBytes { input in
                try! decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
            }
            status = progress.status
            let count = span.finalize(for: output)
            bytes += output[..<count]
            offset &+= progress.consumed
        }
        guard bytes.count == decodedSize, bytes.count >= 256 else { return false }
        func be32(_ at: Int) -> Int {
            bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
        }
        let (dataOffset, mapOffset, dataLength, mapLength) = (be32(0), be32(4), be32(8), be32(12))
        return dataOffset + dataLength == mapOffset && mapOffset + mapLength == bytes.count
            && bytes[mapOffset..<mapOffset + 16] == bytes[0..<16]
    }

    /// Whether the sample is there: only its file's existence, checked when registering.
    static var available: Bool {
        FileManager.default.fileExists(atPath: TestData.directory(set: "stuffit-samples").appending(path: file).path(percentEncoded: false))
    }
}

/// Some milliseconds an iteration: up to 100 iterations, at most 2 s.
func registerStuffItDarkhorseBenchmarks() {
    let fixture = Lazy { () -> StuffItDarkhorseFixture in
        let fixture = StuffItDarkhorseFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt Darkhorse: wrong output")
        return fixture
    }
    guard StuffItDarkhorseFixture.available else { return }
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(2), maxIterations: 100
    )
    register("StuffIt Darkhorse decode (resource fork, 923 KB)", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}

/// Decoding allocates nothing once the window is allocated (setup's run), makes no system calls, and never leaves its
/// thread: zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:StuffItDarkhorse.*'
func registerStuffItDarkhorseAllocationBenchmarks() {
    let fixture = Lazy { StuffItDarkhorseFixture()! }
    guard StuffItDarkhorseFixture.available else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(2),
        maxIterations: 20,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    register("Allocations:StuffItDarkhorse_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}
