import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import CabinetTestArchives
import Foundation

// Cabinets' codecs (`CabinetDecoder`) memory to memory, a block at a time, a decoder made once and reused, into one buffer:
// Microsoft's DirectX cabinets (`Tools/test-data fetch cabinet-packages cabinet-samples`; rows only where they are) and data
// packed here by the tests' encoders, whose Quantum has no other source. Setup checks the output.

final class CabinetFixture {
    let folder: TestCabinet.Folder
    let decodedSize: Int
    let method: CabinetMethod
    var decoder = CabinetDecoder()
    let output: UnsafeMutableRawBufferPointer

    init(_ folder: TestCabinet.Folder) {
        self.folder = folder
        method = try! CabinetMethod(typeCompress: UInt16(folder.type))
        decodedSize = folder.blocks.reduce(0) { $0 + $1.count }
        output = .allocate(byteCount: decodedSize, alignment: 64)
    }

    /// The first folder of a cabinet of the samples.
    convenience init(sample: String) {
        self.init(TestCabinet.folders(of: [UInt8](try! Data(contentsOf: Self.url(sample))))[0])
    }

    deinit { output.deallocate() }

    func decode() -> Int {
        try! decoder.reset(method)
        var span = OutputRawSpan(buffer: output, initializedCount: 0)
        for block in folder.blocks {
            let packed = block.packed
            try! decoder.decompress(packed.span.bytes, byteCount: block.count, into: &span)
        }
        return span.finalize(for: output)
    }

    static func url(_ sample: String) -> URL { TestData.directory(set: "cabinet-samples").appending(path: sample) }

    static func isAvailable(_ sample: String) -> Bool {
        FileManager.default.fileExists(atPath: url(sample).path(percentEncoded: false))
    }

    /// `count` bytes with matches near and far, and calls: what every path of the decoders meets.
    static func data(_ count: Int) -> [UInt8] {
        var random = SplitMix64(seed: 21)
        var data: [UInt8] = []
        data.reserveCapacity(count + 100)
        while data.count < count {
            let step = random.next()
            switch step % 4 {
            case 0:
                for _ in 0..<(step >> 8 % 40) {
                    data.append(UInt8(truncatingIfNeeded: random.next()))
                }
            case 1: data += [0xE8, UInt8(truncatingIfNeeded: step >> 8), UInt8(truncatingIfNeeded: step >> 16), 0, 0]
            default:
                guard data.count > 10 else { continue }
                let distance = 1 + Int((step >> 8) % UInt64(step & 64 == 0 ? data.count : min(data.count, 1000)))
                for _ in 0..<(3 + (step >> 40) % 30) {
                    data.append(data[data.count - distance])
                }
            }
        }
        return Array(data[..<count])
    }

    /// A fixture of ``data(_:)`` as `pack` packs it, its output checked.
    static func packed(_ count: Int, _ pack: @escaping ([UInt8]) -> TestCabinet.Folder) -> Lazy<CabinetFixture> {
        Lazy {
            let data = data(count), fixture = CabinetFixture(pack(data))
            precondition(fixture.decode() == count && fixture.output.elementsEqual(data), "A cabinet codec: wrong output")
            return fixture
        }
    }

    static let lzx = packed(1 << 20) { .lzx($0, windowBits: 18, translationSize: 1 << 20) }
    static let quantum = packed(1 << 20) { .quantum($0, windowBits: 18) }
    static let msZip = packed(1 << 20) { .msZip($0) }
}

func registerCabinetBenchmarks() {
    let configuration = Benchmark.Configuration(metrics: [.wallClock, .instructions, .cycles, .throughput], maxDuration: .seconds(2), maxIterations: 100)
    for (name, sample) in [
        ("LZX decode (d3dcsx_42 x86, 5.5 MB)", "Aug2009_d3dcsx_42_x86.cab"), ("MSZIP decode (MDX1 archive, 4.2 MB)", "Apr2006_MDX1_x86_Archive.cab"),
    ] where CabinetFixture.isAvailable(sample) {
        register(name, configuration: configuration, Lazy { CabinetFixture(sample: sample) }, check: { $1 == $0.decodedSize }) { $0.decode() }
    }
    for (name, fixture) in [
        ("LZX decode (generated, calls, 1 MB)", CabinetFixture.lzx), ("Quantum decode (generated, 1 MB)", CabinetFixture.quantum),
    ] {
        register(name, configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { $0.decode() }
    }
}

/// Decoding, resets included, allocates nothing and makes no system calls: zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:(LZX|Quantum|MSZIP).*'
func registerCabinetAllocationBenchmarks() {
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches], warmupIterations: 1, maxDuration: .seconds(3), maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    for (name, fixture) in [("LZX", CabinetFixture.lzx), ("Quantum", CabinetFixture.quantum), ("MSZIP", CabinetFixture.msZip)] {
        register("Allocations:\(name)_decode", configuration: configuration, fixture, check: { $1 == $0.decodedSize }) { $0.decode() }
    }
}
