import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import PKZIPTestArchives

// ZIP's methods 1 through 6 memory to memory through `ChunkedDecompressor`, as NativeZip decodes them, the decoder made once
// and reused, and each entry's CRC-32. hwzip's archives of 20 MB of text and of binary data: the zip-legacy set, skipped
// without it. Setup checks the CRCs.

final class PKZIPFixture {
    let files: [PKZIPTestFile]
    let decodedSize: Int
    var chunks: ChunkedDecompressor

    /// - Parameter chunkSize: Entries larger than this are decoded in pieces.
    init(_ url: URL, chunkSize: Int = ChunkedDecompressor.defaultChunkSize) {
        chunks = ChunkedDecompressor(chunkSize: chunkSize)
        files = try! PKZIPTestFile.files([UInt8](Data(contentsOf: url)))
        decodedSize = files.reduce(0) { $0 + $1.size }
    }

    /// Decodes every entry; returns the bytes decoded, or -1 for a CRC that doesn't match.
    func decode() -> Int {
        var produced = 0
        for index in files.indices {
            let size = files[index].size
            guard let coding = files[index].coding else { return -1 }
            var crc = CRC32()
            // Unsafe input borrowed for the closure, within which the entry is decoded whole.
            files[index].packed.withUnsafeBytes { input in
                chunks.borrowInput(input)
                try! chunks.start(.pkzip(coding, decodedSize: size), decodedSize: size)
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

enum PKZIPInputs {
    static let large: [(label: String, name: String)] = [
        ("Shrink", "shrink"), ("Reduce 1", "reduce1"), ("Reduce 4", "reduce4"), ("Implode 4K, 2 codes", "implode-4k-2"), ("Implode 8K, 3 codes", "implode-8k-3"),
    ]

    static func file(_ name: String) -> URL { TestData.directory(set: "zip-legacy").appending(path: "\(name).zip") }
    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
}

/// 15–70 ms an iteration.
func registerPKZIPBenchmarks() {
    let configuration = Benchmark.Configuration(metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(2), maxIterations: 20)
    for input in PKZIPInputs.large {
        for content in ["text", "binary"] {
            let url = PKZIPInputs.file("\(input.name)-\(content)-large")
            guard PKZIPInputs.exists(url) else { continue }
            let fixture = Lazy { PKZIPFixture(url) }
            register("ZIP \(input.label) decode (hwzip, \(content), 21 MB)", configuration: configuration, fixture, check: { $1 == $0.decodedSize && $1 > 0 }) {
                $0.decode()
            }
        }
    }
}

/// Decoding allocates nothing, makes no system calls, and never leaves its thread, for a 1 MB entry decoded in chunks of 64
/// KiB and in one call, and from one method to the next (2 ms or so: longer rows count the machine's other work as context
/// switches): zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:ZIP_.*'
func registerPKZIPAllocationBenchmarks() {
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches], warmupIterations: 1, maxDuration: .seconds(2), maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    for (label, name, chunkSize) in [
        ("Shrink", "shrink-text-medium", 64 << 10), ("Reduce", "reduce4-text-medium", 64 << 10), ("Implode", "implode-8k-3-text-medium", 64 << 10),
        ("Implode_whole", "implode-8k-2-text-medium", 1 << 20), ("mixed", "mixed", 1 << 20),
    ] where PKZIPInputs.exists(PKZIPInputs.file(name)) {
        let fixture = Lazy { PKZIPFixture(PKZIPInputs.file(name), chunkSize: chunkSize) }
        register("Allocations:ZIP_\(label)_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize && $1 > 0 }) { $0.decode() }
    }
}
