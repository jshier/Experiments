import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// StuffIt's method 15 (`StuffItArsenicDecoder`) memory to memory: the stuffit-samples set's four largest Arsenic forks
// (2.95 MB decoded: System 3.1.1's Guided Tour disk image, 838 KB at 2.2:1; XLerator Utilities' disk image, 819 KB at
// 14:1; ResEdit 2.1.1's resource fork, 694 KB at 1.6:1; Excel 2.2's disk image, 593 KB at 1.1:1), a decoder made once
// and reused, into a 1 MiB output buffer that's overwritten. The decoder checks each stream's CRC-32 (a mismatch
// traps); setup checks the sizes.

final class StuffItArsenicFixture {
    struct Fork {
        var packed: [UInt8]
        var size: Int
    }

    let forks: [Fork]
    let decodedSize: Int
    var decoder = StuffItArsenicDecoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 64)

    /// Each archive's largest Arsenic fork of the kind named ("rsrc" or "data").
    init?(_ inputs: [(file: String, fork: String)]) {
        var forks: [Fork] = []
        for input in inputs {
            let url = TestData.directory(set: "stuffit-samples").appending(path: input.file)
            guard let data = try? Data(contentsOf: url) else { return nil }
            let bytes = [UInt8](data)
            guard let fork = StuffItTestFork.stuffIt5Forks(bytes)?.filter({ $0.fork == input.fork && $0.method == 15 })
                .max(by: { $0.size < $1.size }) else { return nil }
            forks.append(Fork(packed: Array(bytes[fork.range]), size: fork.size))
        }
        self.forks = forks
        decodedSize = forks.reduce(0) { $0 + $1.size }
    }

    deinit { output.deallocate() }

    /// Decodes every fork; returns the bytes decoded.
    @inline(__always)
    func decode() -> Int {
        var produced = 0
        for fork in forks {
            decoder.reset(decodedSize: fork.size)
            var offset = 0
            var status = TransformStatus.needsInput
            while status != .finished {
                var span = OutputRawSpan(buffer: output, initializedCount: 0)
                let progress = fork.packed.span.bytes.extracting(offset...).withUnsafeBytes { input in
                    try! decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
                }
                status = progress.status
                produced &+= span.finalize(for: output)
                offset &+= progress.consumed
            }
        }
        return produced
    }

    static let largest: [(file: String, fork: String)] = [
        ("StuffItReader/System-3-1-1.sit", "data"), ("StuffItReader/XLerator-Utilities-v2.sit", "data"),
        ("StuffItReader/ResEdit-2.1-1.sit", "rsrc"), ("StuffItReader/Microsoft Excel 2.2 for Macintosh.img.sit", "data"),
    ]

    /// Whether the samples are there: only their files' existence, checked when registering (reading them waits for setup).
    static var available: Bool {
        largest.allSatisfy { input in
            FileManager.default.fileExists(atPath: TestData.directory(set: "stuffit-samples").appending(path: input.file).path(percentEncoded: false))
        }
    }
}

/// 20 iterations, at most 5 s.
func registerStuffItArsenicBenchmarks() {
    let fixture = Lazy { () -> StuffItArsenicFixture in
        let fixture = StuffItArsenicFixture(StuffItArsenicFixture.largest)!
        precondition(fixture.decode() == fixture.decodedSize, "StuffIt Arsenic: wrong output")
        return fixture
    }
    guard StuffItArsenicFixture.available else { return }
    let configuration = Benchmark.Configuration(
        metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(3), maxIterations: 20
    )
    register("StuffIt Arsenic decode (4 forks, 2.95 MB)", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}

/// Decoding allocates nothing, makes no system calls, and never leaves its thread, once the decoder has the largest
/// block's memory (the warm-up's): zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:StuffItArsenic.*'
func registerStuffItArsenicAllocationBenchmarks() {
    let fixture = Lazy { StuffItArsenicFixture(StuffItArsenicFixture.largest)! }
    guard StuffItArsenicFixture.available else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(3),
        maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    register("Allocations:StuffItArsenic_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}
