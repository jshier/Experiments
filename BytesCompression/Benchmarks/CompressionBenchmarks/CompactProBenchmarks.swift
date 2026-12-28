import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// Compact Pro's forks memory to memory (`CompactProDecoder`), made once and reused, into a 1 MiB output buffer that's
// overwritten: every fork of the compactpro-archives set (25 real archives), those compressed with LZ77 and Huffman codes and those with
// runs alone, and each file's CRC-32. Setup checks the CRCs.

final class CompactProFixture {
    struct Fork {
        var packed: [UInt8]
        var size: Int
        /// Its bytes' CRC-32, as the first decoding gave them.
        var crc: UInt32
    }

    let coding: CompactProDecoder.Coding
    let forks: [Fork]
    let decodedSize: Int
    var decoder = CompactProDecoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 64)

    static let directory = TestData.directory(set: "compactpro-archives")

    init(_ coding: CompactProDecoder.Coding) {
        self.coding = coding
        var forks: [Fork] = []
        for name in try! FileManager.default.contentsOfDirectory(atPath: Self.directory.path(percentEncoded: false)).sorted() {
            let bytes = try! [UInt8](Data(contentsOf: Self.directory.appending(path: name)))
            for fork in CompactProTestArchive.forks(bytes) ?? [] where fork.isLZH == (coding == .lzh) {
                forks.append(Fork(packed: Array(bytes[fork.range]), size: fork.size, crc: 0))
            }
        }
        var decoder = CompactProDecoder()
        for index in forks.indices {
            decoder.reset(coding, decodedSize: forks[index].size)
            let packed = forks[index].packed
            var whole: [UInt8] = []
            try! whole.append(writingUpTo: forks[index].size) { (output: inout OutputRawSpan) throws(BytesError) in
                _ = try decoder.transform(packed.span.bytes, into: &output, flush: .finish)
            }
            forks[index].crc = CRC32.checksum(whole.span.bytes)
        }
        self.forks = forks
        decodedSize = forks.reduce(0) { $0 + $1.size }
    }

    deinit { output.deallocate() }

    /// Decodes every fork; returns the bytes decoded, or -1 for one whose bytes aren't what they were.
    func decode() -> Int {
        var produced = 0
        for index in forks.indices {
            decoder.reset(coding, decodedSize: forks[index].size)
            var crc = CRC32()
            var consumed = 0
            forks[index].packed.withUnsafeBytes { input in
                while true {
                    var span = OutputRawSpan(buffer: output, initializedCount: 0)
                    let progress = try! decoder.transform(RawSpan(_unsafeBytes: input[consumed...]), into: &span, flush: .finish)
                    let count = span.finalize(for: output)
                    crc.update(RawSpan(_unsafeBytes: output[..<count]))
                    consumed += progress.consumed
                    produced += count
                    if progress.status == .finished { break }
                }
            }
            guard crc.value == forks[index].crc else { return -1 }
        }
        return produced
    }
}

/// The set's archives are checked against their own CRCs by the tests; here, that every iteration gives the first's bytes. The
/// allocation rows' thresholds are zero: decoding allocates nothing, makes no system calls, and never leaves its thread.
func registerCompactProBenchmarks() {
    guard FileManager.default.fileExists(atPath: CompactProFixture.directory.path(percentEncoded: false)) else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    for (label, coding) in [("LZH", CompactProDecoder.Coding.lzh), ("runs", .runs)] {
        let fixture = Lazy { CompactProFixture(coding) }
        register(
            "Compact Pro \(label) decode (real archives)",
            configuration: .init(metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(1), maxIterations: 100),
            fixture, check: { $1 == $0.decodedSize && $1 > 0 }
        ) { $0.decode() }
        register(
            "Allocations:CompactPro_\(label)_decode",
            configuration: .init(
                metrics: [.mallocCountTotal, .syscalls, .contextSwitches], warmupIterations: 1, maxDuration: .seconds(2), maxIterations: 5,
                thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
            ),
            fixture, check: { $1 == $0.decodedSize && $1 > 0 }
        ) { $0.decode() }
    }
}
