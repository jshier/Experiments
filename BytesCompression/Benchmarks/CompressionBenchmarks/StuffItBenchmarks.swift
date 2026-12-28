import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// StuffIt's method 13 (`StuffIt13Decoder`) memory to memory: the stuffit-samples set's three largest method-13 forks
// (2.43 MB decoded: StuffIt-Go's SITv1-13 resource fork, 846 KB of 68k code; StuffItReader's DART 1.5.3 data fork,
// 819 KB; OrgPlus 1.0's resource fork, 767 KB), a decoder made once and reused, into a 1 MiB output buffer that's
// overwritten. Setup checks each fork's CRC-16.

final class StuffIt13Fixture {
    struct Fork {
        var packed: [UInt8]
        var size: Int
        var crc: UInt16
    }

    let forks: [Fork]
    let decodedSize: Int
    var decoder = StuffIt13Decoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 64)

    init?(_ inputs: [(file: String, fork: String)]) {
        var forks: [Fork] = []
        for input in inputs {
            let url = TestData.directory(set: "stuffit-samples").appending(path: input.file)
            guard let data = try? Data(contentsOf: url) else { return nil }
            let bytes = [UInt8](data)
            guard let fork = StuffItTestFork.forks(bytes)?.first(where: { $0.fork == input.fork && $0.method == 13 }) else {
                return nil
            }
            forks.append(Fork(packed: Array(bytes[fork.range]), size: fork.size, crc: fork.crc))
        }
        self.forks = forks
        decodedSize = forks.reduce(0) { $0 + $1.size }
    }

    deinit { output.deallocate() }

    /// Decodes every fork, `consume` given each output chunk with its fork's index; returns the bytes decoded.
    @inline(__always)
    func decodeAll(_ consume: (Int, RawSpan) -> Void) -> Int {
        var produced = 0
        for (index, fork) in forks.enumerated() {
            decoder.reset(decodedSize: fork.size)
            var offset = 0
            var status = TransformStatus.needsInput
            while status != .finished {
                var span = OutputRawSpan(buffer: output, initializedCount: 0)
                let progress = fork.packed.span.bytes.extracting(offset...).withUnsafeBytes { input in
                    try! decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
                }
                status = progress.status
                let count = span.finalize(for: output)
                consume(index, RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: output[..<count])))
                produced &+= count
                offset &+= progress.consumed
            }
        }
        return produced
    }

    func decode() -> Int { decodeAll { _, _ in } }

    func decodesCorrectly() -> Bool {
        var crcs = [CRC16ARC](repeating: CRC16ARC(), count: forks.count)
        let produced = decodeAll { index, chunk in crcs[index].update(chunk) }
        return produced == decodedSize && forks.indices.allSatisfy { crcs[$0].value == forks[$0].crc }
    }

    static let largest: [(file: String, fork: String)] = [
        ("StuffIt-Go/SITv1-13.sit", "rsrc"), ("StuffItReader/DART-153.sit", "data"), ("StuffItReader/OrgPlus1.0.sit", "rsrc"),
    ]

    /// Whether the samples are there: only their files' existence, checked when registering (reading them waits for setup).
    static var available: Bool {
        largest.allSatisfy { input in
            FileManager.default.fileExists(atPath: TestData.directory(set: "stuffit-samples").appending(path: input.file).path(percentEncoded: false))
        }
    }
}

/// About 10 ms an iteration: 100 iterations, at most 5 s.
func registerStuffItBenchmarks() {
    let fixture = Lazy { () -> StuffIt13Fixture in
        let fixture = StuffIt13Fixture(StuffIt13Fixture.largest)!
        precondition(fixture.decodesCorrectly(), "StuffIt 13: wrong output")
        return fixture
    }
    guard StuffIt13Fixture.available else { return }
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(3), maxIterations: 100
    )
    register("StuffIt 13 decode (3 forks, 2.43 MB)", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}

/// Decoding allocates nothing, makes no system calls, and never leaves its thread: zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:StuffIt.*'
func registerStuffItAllocationBenchmarks() {
    let fixture = Lazy { StuffIt13Fixture(StuffIt13Fixture.largest)! }
    guard StuffIt13Fixture.available else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(3),
        maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    register("Allocations:StuffIt13_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}
