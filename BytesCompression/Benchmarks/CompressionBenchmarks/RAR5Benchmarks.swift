import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation

// RAR5 decoding: `RAR5Decoder` memory to memory, a decoder made once and reused, every file of an archive in order (a
// solid stream continued across its files, a split file's parts across volumes), into a 4 MiB output buffer that's
// overwritten (as extraction's chunks are). `+ CRC-32` adds the check `7zz t` and `unrar t` make, for comparing with
// them by process (`Tools/compare-commands`; RESULTS.md's RAR5 table).
//
// Inputs, from `Tools/test-data` sets (missing ones aren't registered):
// - solid VTK: rar-corpora's zenodo-rar5-solid (1.78 GB from 189 MB, 32 MB dictionary): matches, mostly 20–26 bytes
//   from 1–32 MB back.
// - sg2: rar-corpora's zenodo-rar5-multivolume, seven volumes.
// - Braid: rar-samples' sharpcompress/Rar.issue1050.rar (14.9 MB from 4.2 MB): binary model data, literal-heavy.
// - zeros: rar-samples' junrar rar7-md6g.rar (4.56 GB from 184 KB, RAR7's 6 GB dictionary): the longest matches.

/// The files of an unencrypted RAR5 archive's volumes, as the decoder takes them (the archive layer proper is
/// NativeRar's: this reads only what decoding needs, trusting the input).
final class RAR5Fixture {
    struct File {
        /// The packed data: (volume, range) parts.
        var parts: [(volume: Int, range: Range<Int>)]
        var unpackedSize: Int?
        var crc: UInt32?
        var dictionarySize: Int
        var extendedDistances: Bool
        var solid: Bool
    }

    let volumes: [[UInt8]]
    let files: [File]
    let unpackedSize: Int
    var decoder = RAR5Decoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 64)

    init(_ urls: [URL]) {
        volumes = urls.map { Array(try! Data(contentsOf: $0)) }
        var files: [File] = []
        for (index, volume) in volumes.enumerated() {
            for (file, splitBefore) in Self.files(volume, volume: index) {
                if splitBefore {
                    files[files.count - 1].parts += file.parts
                    files[files.count - 1].crc = file.crc
                } else {
                    files.append(file)
                }
            }
        }
        self.files = files
        unpackedSize = files.reduce(0) { $0 + ($1.unpackedSize ?? 0) }
    }

    deinit { output.deallocate() }

    /// The compressed files of a volume, each with whether it continues the previous volume's last.
    static func files(_ bytes: [UInt8], volume: Int) -> [(File, Bool)] {
        var position = 8
        func vint() -> Int {
            var value = 0, shift = 0
            while true {
                let byte = bytes[position]
                position += 1
                value |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
        }
        var files: [(File, Bool)] = []
        while position + 7 <= bytes.count {
            position += 4
            let headerSize = vint()
            let headerEnd = position + headerSize
            let type = vint(), flags = vint()
            if flags & 1 != 0 { _ = vint() }
            let dataSize = flags & 2 != 0 ? vint() : 0
            if type == 5 { break }
            if type == 2 {
                let fileFlags = vint(), unpacked = vint()
                _ = vint()
                if fileFlags & 2 != 0 { position += 4 }
                var crc: UInt32?
                if fileFlags & 4 != 0 {
                    crc = (0..<4).reduce(0) { $0 | UInt32(bytes[position + $1]) << (8 * $1) }
                    position += 4
                }
                let info = vint()
                let version = info & 0x3F
                var dictionary = 0x20000 << ((info >> 10) & (version == 0 ? 0x0F : 0x1F))
                if version == 1 { dictionary += dictionary / 32 * ((info >> 15) & 0x1F) }
                if fileFlags & 1 == 0 && (info >> 7) & 7 != 0 {
                    files.append((File(
                        parts: [(volume, headerEnd..<(headerEnd + dataSize))],
                        unpackedSize: fileFlags & 8 != 0 ? nil : unpacked, crc: flags & 0x10 != 0 ? nil : crc,
                        dictionarySize: dictionary, extendedDistances: version == 1 && info & 0x10_0000 == 0,
                        solid: info & 0x40 != 0
                    ), flags & 0x08 != 0))
                }
            }
            position = headerEnd + dataSize
        }
        return files
    }

    /// Decodes every file, `consume` given each output chunk with its file's index; returns the bytes decoded.
    @inline(__always)
    func decodeAll(_ consume: (Int, RawSpan) -> Void) -> Int {
        var produced = 0
        for (index, file) in files.enumerated() {
            try! decoder.start(
                dictionarySize: file.dictionarySize, extendedDistances: file.extendedDistances, solid: file.solid,
                unpackedSize: file.unpackedSize
            )
            var part = 0
            var offset = file.parts[0].range.lowerBound
            while !decoder.isFinished {
                let (volume, range) = file.parts[part]
                let ended = part == file.parts.count - 1
                var span = OutputRawSpan(buffer: output, initializedCount: 0)
                let bytes = volumes[volume]
                let consumed = bytes.span.bytes.extracting(offset..<range.upperBound).withUnsafeBytes { input in
                    try! decoder.decode(RawSpan(_unsafeBytes: input), inputEnded: ended, into: &span)
                }
                let count = span.finalize(for: output)
                consume(index, RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: output[..<count])))
                produced &+= count
                offset &+= consumed
                if offset == range.upperBound && !ended {
                    part += 1
                    offset = file.parts[part].range.lowerBound
                }
            }
        }
        return produced
    }

    func decode() -> Int { decodeAll { _, _ in } }

    /// Whether every file decodes to its CRC-32 (and the sizes add up), in one pass.
    func decodesCorrectly() -> Bool {
        var crcs = [CRC32](repeating: CRC32(), count: files.count)
        let produced = decodeAll { index, chunk in crcs[index].update(chunk) }
        return produced == unpackedSize && files.indices.allSatisfy { index in files[index].crc.map { $0 == crcs[index].value } ?? true }
    }
}

enum RAR5Inputs {
    /// Label, set, and volumes (paths in the set).
    static let all: [(label: String, set: String, volumes: [String])] = [
        ("solid VTK (1.78 GB)", "rar-corpora", ["zenodo-rar5-solid/local3b_kf5_15_utm_vtk.rar"]),
        ("sg2, 7 volumes", "rar-corpora", (1...7).map { "zenodo-rar5-multivolume/sg2.part0\($0).rar" }),
        ("Braid (14.9 MB)", "rar-samples", ["sharpcompress/Rar.issue1050.rar"]),
        ("zeros (4.56 GB)", "rar-samples", ["junrar/test/resources/com/github/junrar/rar7/rar7-md6g.rar"]),
    ]

    static func urls(set: String, volumes: [String]) -> [URL]? {
        let urls = volumes.map { TestData.directory(set: set).appending(path: $0) }
        return urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } ? urls : nil
    }

    /// Up to 5 s a benchmark: inputs decoding in 0.01–1.3 s, 3 samples (as many as fit), setup's checked run the warmup.
    static var configuration: Benchmark.Configuration {
        .init(
            metrics: [.wallClock, .instructions, .throughput],
            warmupIterations: 0,
            scalingFactor: .one,
            maxDuration: .seconds(5),
            maxIterations: 3
        )
    }
}

/// Each input decoded, and decoded with each chunk's CRC-32; setup checks every file's CRC-32 first.
func registerRAR5Benchmarks() {
    for input in RAR5Inputs.all {
        guard let urls = RAR5Inputs.urls(set: input.set, volumes: input.volumes) else { continue }
        let fixture = Lazy { () -> RAR5Fixture in
            let fixture = RAR5Fixture(urls)
            precondition(fixture.decodesCorrectly(), "RAR5 \(input.label): wrong output")
            return fixture
        }
        register("RAR5 decode \(input.label): Bytes", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
            f.decode()
        }
        register("RAR5 decode \(input.label): Bytes + CRC-32", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
            var crc = CRC32()
            let produced = f.decodeAll { _, chunk in crc.update(chunk) }
            blackHole(crc.value)
            return produced
        }
    }
}

/// Decoding allocates nothing once a decoder has its window, makes no system calls, and never leaves its thread:
/// zero thresholds in `Thresholds/`.
///
///     swift package --disable-sandbox benchmark thresholds check --filter 'Allocations:RAR5.*'
func registerRAR5AllocationBenchmarks() {
    guard let urls = RAR5Inputs.urls(set: "rar-samples", volumes: ["sharpcompress/Rar.issue1050.rar"]) else { return }
    let fixture = Lazy { RAR5Fixture(urls) }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(5),
        maxIterations: 5,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    register("Allocations:RAR5_decode_Braid", configuration: configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
}
