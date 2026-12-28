import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import LHATestArchives

// LHA's methods memory to memory through `ChunkedDecompressor`, as NativeLha decodes them, the decoder made once and
// reused, and each file's CRC-16. Setup checks the CRCs.
//
// - Silesia's dickens, xml, samba, and mozilla (88.4 MB) as LHa for UNIX writes `-lh5-` and `-lh7-`, dickens and xml
//   (15.5 MB) as `-lh1-`, and 2,000 small `-lh5-` files (8.9 MB): the lha-large set, skipped without it.
// - The long files of lhasa's test archives, one per method (1.24 MB; LHARK's 400 KB): the lha-samples set, for the
//   allocation rows and the methods nobody writes.

final class LHAFixture {
    struct File {
        var packed: [UInt8]
        var coding: LHACoding
        var size: Int
        var crc: UInt16
    }

    let files: [File]
    let decodedSize: Int
    var chunks = ChunkedDecompressor()

    init(_ url: URL) {
        let bytes = [UInt8](try! Data(contentsOf: url))
        files = LHATestFile.files(bytes).compactMap { file in
            let coding: LHACoding
            switch file.method {
            case "-lh1-": coding = .lh1
            case "-lh4-", "-lh5-": coding = .lh5
            case "-lh7-": coding = file.isLHARK ? .lhark : .lh7
            case "-lhx-": coding = .lhx
            case "-lzs-": coding = .lzs
            case "-lz5-": coding = .lz5
            default: return nil
            }
            return File(packed: Array(bytes[file.range]), coding: coding, size: file.size, crc: file.crc)
        }
        decodedSize = files.reduce(0) { $0 + $1.size }
    }

    /// Decodes every file; returns the bytes decoded, or -1 for a CRC that doesn't match.
    func decode() -> Int {
        var produced = 0
        for index in files.indices {
            let coding = files[index].coding, size = files[index].size
            var crc = CRC16ARC()
            // Unsafe input borrowed for the closure, within which the file is decoded whole.
            files[index].packed.withUnsafeBytes { input in
                chunks.borrowInput(input)
                try! chunks.start(.lha(coding, decodedSize: size), decodedSize: size)
                while case let .chunk(bytes, finished) = try! chunks.nextChunk(into: 0) {
                    crc.update(RawSpan(_unsafeBytes: bytes))
                    produced &+= bytes.count
                    if finished { break }
                }
            }
            guard crc.value == files[index].crc else { return -1 }
        }
        return produced
    }
}

enum LHAInputs {
    static let large: [(label: String, name: String, iterations: Int)] = [
        ("lh1 decode (Silesia, 2 files, 15.5 MB)", "silesia-lh1", 20), ("lh5 decode (Silesia, 4 files, 88.4 MB)", "silesia-lh5", 20),
        ("lh7 decode (Silesia, 4 files, 88.4 MB)", "silesia-lh7", 20), ("lh5 decode (2,000 small files, 8.9 MB)", "small-lh5", 50),
    ]
    static let samples: [(label: String, name: String)] = [
        ("lh1", "lharc113/long.lzh"), ("lh5", "lha213/lh5_long.lzh"), ("lh7", "lha_unix114i/lh7_long.lzh"), ("lhx", "unlha32/lhx_long.lzh"),
        ("LHARK", "lhark04d/lh7_long.lzh"), ("lz5", "larc333/long.lzs"), ("lzs", "generated/lzs/long.lzs"),
    ]

    static func largeFile(_ name: String) -> URL { TestData.directory(set: "lha-large").appending(path: "\(name).lzh") }
    static func sample(_ name: String) -> URL { TestData.directory(set: "lha-samples").appending(path: "test/archives/\(name)") }
    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
}

/// At most 5 s each: 70–110 ms an iteration for Silesia, 1–5 ms for the samples.
func registerLHABenchmarks() {
    let configuration = { @Sendable (iterations: Int) in
        Benchmark.Configuration(metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(3), maxIterations: iterations)
    }
    for input in LHAInputs.large where LHAInputs.exists(LHAInputs.largeFile(input.name)) {
        let fixture = Lazy { LHAFixture(LHAInputs.largeFile(input.name)) }
        register("LHA \(input.label)", configuration: configuration(input.iterations), fixture, check: { $1 == $0.decodedSize && $1 > 0 }) { $0.decode() }
    }
    for input in LHAInputs.samples where LHAInputs.exists(LHAInputs.sample(input.name)) {
        let fixture = Lazy { LHAFixture(LHAInputs.sample(input.name)) }
        register("LHA \(input.label) decode (lhasa's long file)", configuration: configuration(200), fixture, check: { $1 == $0.decodedSize && $1 > 0 }) {
            $0.decode()
        }
    }
}

/// Decoding allocates nothing, makes no system calls, and never leaves its thread: zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:LHA_.*'
func registerLHAAllocationBenchmarks() {
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches], warmupIterations: 1, maxDuration: .seconds(3), maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    for input in LHAInputs.samples where LHAInputs.exists(LHAInputs.sample(input.name)) {
        let fixture = Lazy { LHAFixture(LHAInputs.sample(input.name)) }
        register("Allocations:LHA_\(input.label)_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize && $1 > 0 }) { $0.decode() }
    }
}
