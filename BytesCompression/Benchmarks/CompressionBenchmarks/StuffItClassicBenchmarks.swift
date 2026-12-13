import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import StuffItTestArchives

// Classic StuffIt's other methods memory to memory, each with its decoder made once and reused, into a 1 MiB output
// buffer that's overwritten; the stuffit-samples set's largest forks of each method (plain archives or MacBinary-wrapped).
// Setup checks each fork's CRC-16.
//
// - Method 2 (Compress: `LZWDecoder`, headerless 14-bit): 2.07 MB in 3 data forks (KiwiEnvelopes 3.1.9, Fortune II,
//   Inside Mac DA).
// - Method 3 (Huffman: `StuffItHuffmanDecoder`): SimpleText's resource fork, 58.8 KB.
// - Method 5 (LZAH: `StuffItLZAHDecoder`): StuffIt Deluxe 2.0.1's updater's data fork and SimpleText's resource fork,
//   482 KB.
// - Method 6 (Fixed Huffman: `StuffItFixedHuffmanDecoder`): StuffIt-Go's three forks (About System 7.5's two and
//   SimpleText's resource fork, whose first block is stored), 80.8 KB.
// - Method 8 (MW: `StuffItMWDecoder`): the corpus's only two distinct forks, 22.0 KB.

final class StuffItClassicFixture<Decoder: ByteTransform & ~Copyable> where Decoder.Failure == BytesError {
    struct Fork {
        var packed: [UInt8]
        var size: Int
        var crc: UInt16
    }

    let forks: [Fork]
    let decodedSize: Int
    var decoder: Decoder
    let reset: (inout Decoder, Int) -> Void
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 64)

    init?(_ inputs: [(file: String, fork: String)], method: Int, decoder: consuming Decoder, reset: @escaping (inout Decoder, Int) -> Void) {
        var forks: [Fork] = []
        for (index, input) in inputs.enumerated() {
            let url = TestData.directory(set: "stuffit-samples").appending(path: input.file)
            guard let data = try? Data(contentsOf: url) else { return nil }
            let bytes = [UInt8](data)
            // An input repeated names the file's next fork of its kind.
            let repeats = inputs[..<index].count { $0 == input }
            let matches = StuffItTestFork.classicForks(inFile: bytes)?.filter { $0.fork == input.fork && $0.method == method } ?? []
            guard repeats < matches.count else { return nil }
            let fork = matches[repeats]
            forks.append(Fork(packed: Array(bytes[fork.range]), size: fork.size, crc: fork.crc))
        }
        self.forks = forks
        decodedSize = forks.reduce(0) { $0 + $1.size }
        self.decoder = decoder
        self.reset = reset
    }

    deinit { output.deallocate() }

    /// Decodes every fork, `consume` given each output chunk with its fork's index; returns the bytes decoded.
    @inline(__always)
    func decodeAll(_ consume: (Int, RawSpan) -> Void) -> Int {
        var produced = 0
        for (index, fork) in forks.enumerated() {
            reset(&decoder, fork.size)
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
}

/// The benchmarked forks of each method, and how to make their fixtures.
enum StuffItClassicInputs {
    static let compress: [(file: String, fork: String)] = [
        ("archive.org-Macintosh_Garden_Applications_2021_K/KiwiEnvelopes_3.1.9_USA.sit", "data"), ("funet-mac-cdev/fortuneii.sit", "data"),
        ("funet-mac-da/insidemac.sit", "data"),
    ]
    static let huffman: [(file: String, fork: String)] = [("StuffIt-Go/v1-lzw-fast.sit", "rsrc")]
    static let lzah: [(file: String, fork: String)] = [("funet-mac-arcers/stuffitdeluxe201upd.sit", "data"), ("StuffIt-Go/v1-lzw+h-better.sit", "rsrc")]
    static let mw: [(file: String, fork: String)] = [("StuffIt-Go/v1-huffman-optimal.sit", "data"), ("StuffIt-Go/v1-huffman-optimal.sit", "rsrc")]
    static let fixedHuffman: [(file: String, fork: String)] = [
        ("StuffIt-Go/v1-fhf-faster.sit", "rsrc"), ("StuffIt-Go/v1-fhf-faster.sit", "data"), ("StuffIt-Go/v1-fhf-faster.sit", "rsrc"),
    ]

    /// Whether the samples are there: only their files' existence, checked when registering (reading them waits for setup).
    static var available: Bool {
        (compress + huffman + lzah + mw + fixedHuffman).allSatisfy { input in
            FileManager.default.fileExists(atPath: TestData.directory(set: "stuffit-samples").appending(path: input.file).path(percentEncoded: false))
        }
    }

    static func compressFixture() -> StuffItClassicFixture<LZWDecoder>? {
        StuffItClassicFixture(compress, method: 2, decoder: LZWDecoder()) { $0.reset(maximumBits: 14, blockMode: true, decodedSize: $1) }
    }

    static func huffmanFixture() -> StuffItClassicFixture<StuffItHuffmanDecoder>? {
        StuffItClassicFixture(huffman, method: 3, decoder: StuffItHuffmanDecoder()) { $0.reset(decodedSize: $1) }
    }

    static func lzahFixture() -> StuffItClassicFixture<StuffItLZAHDecoder>? {
        StuffItClassicFixture(lzah, method: 5, decoder: StuffItLZAHDecoder()) { $0.reset(decodedSize: $1) }
    }

    static func mwFixture() -> StuffItClassicFixture<StuffItMWDecoder>? {
        StuffItClassicFixture(mw, method: 8, decoder: StuffItMWDecoder()) { $0.reset(decodedSize: $1) }
    }

    static func fixedHuffmanFixture() -> StuffItClassicFixture<StuffItFixedHuffmanDecoder>? {
        StuffItClassicFixture(fixedHuffman, method: 6, decoder: StuffItFixedHuffmanDecoder()) { $0.reset(decodedSize: $1) }
    }
}

/// Each method's forks, iterations by the work (2–20 ms an iteration for Compress and LZAH, under 1 ms for the
/// others): at most 5 s.
func registerStuffItClassicBenchmarks() {
    guard StuffItClassicInputs.available else { return }
    let configuration = { (iterations: Int) in
        Benchmark.Configuration(metrics: [.wallClock, .instructions, .throughput], maxDuration: .seconds(5), maxIterations: iterations)
    }
    let compress = Lazy { () -> StuffItClassicFixture<LZWDecoder> in
        let fixture = StuffItClassicInputs.compressFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt 2: wrong output")
        return fixture
    }
    register("StuffIt 2 Compress decode (3 forks, 2.07 MB)", configuration: configuration(100), compress, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
    let huffman = Lazy { () -> StuffItClassicFixture<StuffItHuffmanDecoder> in
        let fixture = StuffItClassicInputs.huffmanFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt 3: wrong output")
        return fixture
    }
    register("StuffIt 3 Huffman decode (1 fork, 58.8 KB)", configuration: configuration(1000), huffman, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
    let lzah = Lazy { () -> StuffItClassicFixture<StuffItLZAHDecoder> in
        let fixture = StuffItClassicInputs.lzahFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt 5: wrong output")
        return fixture
    }
    register("StuffIt 5 LZAH decode (2 forks, 482 KB)", configuration: configuration(100), lzah, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
    let mw = Lazy { () -> StuffItClassicFixture<StuffItMWDecoder> in
        let fixture = StuffItClassicInputs.mwFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt 8: wrong output")
        return fixture
    }
    register("StuffIt 8 MW decode (2 forks, 22.0 KB)", configuration: configuration(1000), mw, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
    let fixedHuffman = Lazy { () -> StuffItClassicFixture<StuffItFixedHuffmanDecoder> in
        let fixture = StuffItClassicInputs.fixedHuffmanFixture()!
        precondition(fixture.decodesCorrectly(), "StuffIt 6: wrong output")
        return fixture
    }
    register("StuffIt 6 Fixed Huffman decode (3 forks, 80.8 KB)", configuration: configuration(1000), fixedHuffman, check: { $1 == $0.decodedSize }) { f in
        f.decode()
    }
}

/// Decoding allocates nothing, makes no system calls, and never leaves its thread: zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:StuffIt[23568]_.*'
func registerStuffItClassicAllocationBenchmarks() {
    guard StuffItClassicInputs.available else { return }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(5),
        maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    let compress = Lazy { StuffItClassicInputs.compressFixture()! }
    register("Allocations:StuffIt2_decode", configuration: configuration, compress, check: { $1 == $0.decodedSize }) { f in f.decode() }
    let huffman = Lazy { StuffItClassicInputs.huffmanFixture()! }
    register("Allocations:StuffIt3_decode", configuration: configuration, huffman, check: { $1 == $0.decodedSize }) { f in f.decode() }
    let lzah = Lazy { StuffItClassicInputs.lzahFixture()! }
    register("Allocations:StuffIt5_decode", configuration: configuration, lzah, check: { $1 == $0.decodedSize }) { f in f.decode() }
    let mw = Lazy { StuffItClassicInputs.mwFixture()! }
    register("Allocations:StuffIt8_decode", configuration: configuration, mw, check: { $1 == $0.decodedSize }) { f in f.decode() }
    let fixedHuffman = Lazy { StuffItClassicInputs.fixedHuffmanFixture()! }
    register("Allocations:StuffIt6_decode", configuration: configuration, fixedHuffman, check: { $1 == $0.decodedSize }) { f in f.decode() }
}
