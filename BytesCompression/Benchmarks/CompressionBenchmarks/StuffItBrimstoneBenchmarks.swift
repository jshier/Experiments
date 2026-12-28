import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// StuffIt X's Brimstone (`StuffItBrimstoneDecoder`, PPMd variant G) memory to memory: the stuffit-samples set's largest
// Brimstone stream, Final Vinyl.app's catalog (1,741 bytes packed, 12,771 decoded; a 64 KiB model, order 16), a decoder
// made once and reused, into a 64 KiB output buffer that's overwritten. Each iteration starts the model afresh, as each
// stream does. Setup checks the output against the stream decoded through the test helper's path.

final class StuffItBrimstoneFixture {
    static let file = "archive.org-macgarden-sitx/Final_Vinyl.app_.sitx"

    let packed: [UInt8]
    let decodedSize: Int
    var decoder = StuffItBrimstoneDecoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 64)

    init?() {
        let url = TestData.directory(set: "stuffit-samples").appending(path: Self.file)
        guard let data = try? Data(contentsOf: url), let elements = StuffItXTestElement.elements([UInt8](data)),
              let catalog = elements.first(where: { $0.type == 5 && $0.compression == 0 }), let size = catalog.size else {
            return nil
        }
        packed = catalog.data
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

    /// The output is the catalog: its first entry is the archive's top item, "Final Vinyl.app".
    func decodesCorrectly() -> Bool {
        guard decode() == decodedSize else { return false }
        let bytes = [UInt8](output[..<decodedSize])
        return StuffItXTestElement.firstCatalogName(bytes) == Array("Final Vinyl.app".utf8)
    }

    /// Whether the sample is there: only its file's existence, checked when registering.
    static var available: Bool {
        FileManager.default.fileExists(atPath: TestData.directory(set: "stuffit-samples").appending(path: file).path(percentEncoded: false))
    }
}

/// A fraction of a millisecond an iteration: up to 2,000 iterations, at most 2 s.
func registerStuffItBrimstoneBenchmarks() {
    let fixture = Lazy { () -> StuffItBrimstoneFixture in
        let fixture = StuffItBrimstoneFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt Brimstone: wrong output")
        return fixture
    }
    guard StuffItBrimstoneFixture.available else { return }
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(2), maxIterations: 2000
    )
    register("StuffIt Brimstone decode (catalog, 12.8 KB)", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}

/// Decoding allocates nothing once the model's block is allocated (setup's run), makes no system calls, and never
/// leaves its thread: zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:StuffItBrimstone.*'
func registerStuffItBrimstoneAllocationBenchmarks() {
    let fixture = Lazy { StuffItBrimstoneFixture()! }
    guard StuffItBrimstoneFixture.available else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(2),
        maxIterations: 20,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    register("Allocations:StuffItBrimstone_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}
