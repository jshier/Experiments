import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// StuffIt X's block sorters (`StuffItCyanideDecoder`, compression 1; `StuffItIronDecoder`, compression 6) memory to
// memory: the stuffit-samples set's largest stream of each (Cyanide: BirdFluWAVE.sitx's 6.42 MB stream, 4.22 MB
// packed; Iron: iGlasses.sitx's 2.58 MB stream, 859 KB packed, ST4 blocks), a decoder made once and reused, into a
// 1 MiB output buffer that's overwritten. Setup checks each stream's CRC-32 and size.

final class StuffItXBWTFixture<Decoder: ByteTransform & ~Copyable> where Decoder.Failure == BytesError {
    let packed: [UInt8]
    let decodedSize: Int
    var decoder: Decoder
    let reset: (inout Decoder, Int) -> Void
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 64)

    /// The archive's largest stream of `compression`.
    init?(file: String, compression: Int, decoder: consuming Decoder, reset: @escaping (inout Decoder, Int) -> Void) {
        let url = TestData.directory(set: "stuffit-samples").appending(path: file)
        guard let data = try? Data(contentsOf: url),
              let stream = StuffItXTestStream.streams([UInt8](data))?
                  .filter({ $0.compression == compression && $0.encryption == nil && $0.preprocessing == nil })
                  .max(by: { $0.packed.count < $1.packed.count }), let size = stream.size else { return nil }
        packed = stream.packed
        decodedSize = size
        self.decoder = decoder
        self.reset = reset
        var crc = CRC32()
        precondition(
            decode { crc.update(RawSpan(_unsafeBytes: $0)) } == size && crc.value == stream.crc, "StuffIt X \(compression): wrong output"
        )
    }

    deinit { output.deallocate() }

    /// Decodes the stream; returns the bytes decoded.
    @inline(__always)
    func decode(_ consume: (UnsafeRawBufferPointer) -> Void = { _ in }) -> Int {
        reset(&decoder, decodedSize)
        var produced = 0
        var offset = 0
        var status = TransformStatus.needsInput
        while status != .finished {
            var span = OutputRawSpan(buffer: output, initializedCount: 0)
            let progress = packed.withUnsafeBytes { all in
                try! decoder.transform(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: all[offset...])), into: &span, flush: .finish)
            }
            status = progress.status
            let count = span.finalize(for: output)
            consume(UnsafeRawBufferPointer(rebasing: output[..<count]))
            produced &+= count
            offset &+= progress.consumed
        }
        return produced
    }

    static var cyanideFile: String { "archive.org-misc/BirdFluWAVE.sitx" }
    static var ironFile: String { "archive.org-macgarden-sitx/iGlasses.sitx" }

    /// Whether the samples are there: only their files' existence, checked when registering (reading them waits for setup).
    static var available: Bool {
        [cyanideFile, ironFile].allSatisfy { file in
            FileManager.default.fileExists(atPath: TestData.directory(set: "stuffit-samples").appending(path: file).path(percentEncoded: false))
        }
    }
}

func cyanideFixture() -> StuffItXBWTFixture<StuffItCyanideDecoder> {
    StuffItXBWTFixture(
        file: StuffItXBWTFixture<StuffItCyanideDecoder>.cyanideFile, compression: 1, decoder: StuffItCyanideDecoder(),
        reset: { $0.reset(decodedSize: $1) }
    )!
}

func ironFixture() -> StuffItXBWTFixture<StuffItIronDecoder> {
    StuffItXBWTFixture(
        file: StuffItXBWTFixture<StuffItIronDecoder>.ironFile, compression: 6, decoder: StuffItIronDecoder(),
        reset: { $0.reset(decodedSize: $1) }
    )!
}

/// At most 20 iterations, 5 s.
func registerStuffItXBWTBenchmarks() {
    guard StuffItXBWTFixture<StuffItCyanideDecoder>.available else { return }
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(3), maxIterations: 20
    )
    let cyanide = Lazy { cyanideFixture() }
    register("StuffIt X Cyanide decode (6.42 MB)", configuration: configuration, cyanide, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
    let iron = Lazy { ironFixture() }
    register("StuffIt X Iron decode (2.58 MB)", configuration: configuration, iron, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}

/// Decoding allocates nothing and makes no system calls once the decoder has its block's memory (the warm-up's): zero
/// thresholds in `Thresholds/`. (Context switches aren't held to zero: an iteration takes 80–330 ms, long enough to be
/// preempted on a busy machine.)
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:StuffItX.*'
func registerStuffItXBWTAllocationBenchmarks() {
    guard StuffItXBWTFixture<StuffItCyanideDecoder>.available else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls],
        warmupIterations: 1,
        maxDuration: .seconds(3),
        maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero]
    )
    let cyanide = Lazy { cyanideFixture() }
    register("Allocations:StuffItXCyanide_decode", configuration: configuration, cyanide, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
    let iron = Lazy { ironFixture() }
    register("Allocations:StuffItXIron_decode", configuration: configuration, iron, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}
