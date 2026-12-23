import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import RAR5TestArchives

// RAR 2.9 decoding: `RAR4Decoder` memory to memory, a decoder made once and reused, files of an archive in order, into
// a 4 MiB output buffer that's overwritten (as extraction's chunks are). `+ CRC-32` adds the check `7zz t` and
// `unrar t` make.
//
// Inputs, from `Tools/test-data` sets (missing ones aren't registered):
// - MITgcm: rar-corpora's zenodo-rar4/MITgcm_c67k.rar, its first files to 100 MB (a source tree, 4 MB dictionary,
//   non-solid): ≤ 1 s an iteration (the plan's review 18).
// - tmm030a1: rar-corpora's zenodo-rar20/tmm030a1-tmm025a2.rar (RAR 2.0, solid, 1 MB dictionary), its first files to
//   64 MB.

/// The RAR 2.9 files of an unencrypted RAR4 archive, as the decoder takes them.
final class RAR4Fixture {
    struct File {
        var range: Range<Int>
        var unpackedSize: Int?
        var crc: UInt32?
        var parameters: RAR4Parameters
        var solid: Bool
    }

    let bytes: [UInt8]
    let files: [File]
    let unpackedSize: Int
    var decoder = RAR4Decoder()
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 64)

    /// The archive's compressed files of `versions` (RAR 2.9's by default), up to `prefix` unpacked bytes.
    init(_ url: URL, prefix: Int = .max, versions: Set<Int> = [29]) {
        bytes = Array(try! Data(contentsOf: url))
        var files: [File] = []
        var total = 0
        for entry in RAR5TestEntry.rar4Entries(bytes)! where entry.isCompressedFile && versions.contains(entry.unpackVersion) {
            guard total < prefix else { break }
            files.append(File(
                range: entry.pieces[0].range, unpackedSize: entry.unpackedSize, crc: entry.crc,
                parameters: RAR4Parameters(version: entry.unpackVersion, dictionarySize: entry.dictionarySize),
                solid: entry.solid
            ))
            total += entry.unpackedSize ?? 0
        }
        self.files = files
        unpackedSize = total
    }

    deinit { output.deallocate() }

    /// Decodes every file, `consume` given each output chunk with its file's index; returns the bytes decoded.
    @inline(__always)
    func decodeAll(_ consume: (Int, RawSpan) -> Void) -> Int {
        var produced = 0
        let bytes = bytes
        for (index, file) in files.enumerated() {
            try! decoder.reset(for: file.parameters, solid: file.solid, decodedSize: file.unpackedSize)
            var offset = file.range.lowerBound
            var status = TransformStatus.needsInput
            while status != .finished {
                var span = OutputRawSpan(buffer: output, initializedCount: 0)
                let progress = bytes.span.bytes.extracting(offset..<file.range.upperBound).withUnsafeBytes { input in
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

    /// Whether every file decodes to its CRC-32 (and the sizes add up), in one pass.
    func decodesCorrectly() -> Bool {
        var crcs = [CRC32](repeating: CRC32(), count: files.count)
        let produced = decodeAll { index, chunk in crcs[index].update(chunk) }
        return produced == unpackedSize && files.indices.allSatisfy { index in files[index].crc.map { $0 == crcs[index].value } ?? true }
    }
}

/// MITgcm's first 100 MB decoded, and decoded with each chunk's CRC-32; setup checks every file's CRC-32 first. Its
/// allocations, system calls, and context switches: zero once the decoder has its window.
func registerRAR4Benchmarks() {
    let url = TestData.directory(set: "rar-corpora").appending(path: "zenodo-rar4/MITgcm_c67k.rar")
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
    let fixture = Lazy { () -> RAR4Fixture in
        let fixture = RAR4Fixture(url, prefix: 100 << 20)
        precondition(fixture.decodesCorrectly(), "RAR4 MITgcm: wrong output")
        return fixture
    }
    register("RAR4 decode MITgcm 100 MB: Bytes", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
    register("RAR4 decode MITgcm 100 MB: Bytes + CRC-32", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        var crc = CRC32()
        let produced = f.decodeAll { _, chunk in crc.update(chunk) }
        blackHole(crc.value)
        return produced
    }
    let zero = BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])
    let configuration = Benchmark.Configuration(
        metrics: [.mallocCountTotal, .syscalls, .contextSwitches],
        warmupIterations: 1,
        maxDuration: .seconds(3),
        maxIterations: 3,
        thresholds: [.mallocCountTotal: zero, .syscalls: zero, .contextSwitches: zero]
    )
    register("Allocations:RAR4_decode_MITgcm", configuration: configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
    registerRAR20Benchmarks(configuration)
    registerRAR4PPMdBenchmarks(configuration)
}

/// tmm030a1's first 64 MB (RAR 2.0), decoded, with each chunk's CRC-32, and its allocations (zero).
private func registerRAR20Benchmarks(_ allocations: Benchmark.Configuration) {
    let url = TestData.directory(set: "rar-corpora").appending(path: "zenodo-rar20/tmm030a1-tmm025a2.rar")
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
    let fixture = Lazy { () -> RAR4Fixture in
        let fixture = RAR4Fixture(url, prefix: 64 << 20, versions: [15, 20, 26])
        precondition(fixture.decodesCorrectly(), "RAR 2.0 tmm030a1: wrong output")
        return fixture
    }
    register("RAR4 decode RAR 2.0 tmm030a1 64 MB: Bytes", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
    register(
        "RAR4 decode RAR 2.0 tmm030a1 64 MB: Bytes + CRC-32", configuration: RAR5Inputs.configuration, fixture,
        check: { $1 == $0.unpackedSize }
    ) { f in
        var crc = CRC32()
        let produced = f.decodeAll { _, chunk in crc.update(chunk) }
        blackHole(crc.value)
        return produced
    }
    register("Allocations:RAR4_decode_RAR20_tmm030a1", configuration: allocations, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
}

/// zenodo's S3 (rar-corpora's zenodo-rar4-ppmd/S3.rar: 3,455 files, 2,051 starting with PPMd blocks, 156 MB), every
/// file decoded, and with each chunk's CRC-32 (what `7zz t -mmt1` and `unrar t -mt1` do); its allocations and system
/// calls: zero once the decoder has its window and model.
private func registerRAR4PPMdBenchmarks(_ allocations: Benchmark.Configuration) {
    let url = TestData.directory(set: "rar-corpora").appending(path: "zenodo-rar4-ppmd/S3.rar")
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
    let fixture = Lazy { () -> RAR4Fixture in
        let fixture = RAR4Fixture(url)
        precondition(fixture.decodesCorrectly(), "RAR4 PPMd S3: wrong output")
        return fixture
    }
    register("RAR4 decode PPMd S3: Bytes", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
    register("RAR4 decode PPMd S3: Bytes + CRC-32", configuration: RAR5Inputs.configuration, fixture, check: { $1 == $0.unpackedSize }) { f in
        var crc = CRC32()
        let produced = f.decodeAll { _, chunk in crc.update(chunk) }
        blackHole(crc.value)
        return produced
    }
    register("Allocations:RAR4_decode_PPMd_S3", configuration: allocations, fixture, check: { $1 == $0.unpackedSize }) { f in
        f.decode()
    }
}

/// The VM memory a RAR 2.9 standard filter runs on, filled from a seed (`RAR4FilterReferenceTests`' memory).
final class RAR4FilterFixture {
    let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: 0x40000 + 64, alignment: 64)

    init() {
        var random = SplitMix64(seed: 0x5241_5234_2900_0000)
        memory.copyBytes(from: random.packedBytes(memory.count))
    }

    deinit { memory.deallocate() }

    /// Runs `kind` on a block of `size` bytes; returns its output's first byte.
    @inline(__always)
    func run(_ kind: RAR4FilterKind, r0: UInt32, r1: UInt32 = 0, size: Int) -> UInt8 {
        // Unsafe: the fixture's memory as a span. Safe: `memory` holds `memory.count` bytes, alive with the fixture.
        var span = unsafe memory.mutableBytes
        let (offset, _) = RAR4Decoder.runFilter(kind, memory: &span, r0: r0, r1: r1, r4: UInt32(size), r6: 0)
        return memory[offset]
    }
}

/// RAR 2.9's audio and RGB filters on 128 KiB blocks (the most they take): the corpora run audio (MITgcm 184 times)
/// but never RGB.
func registerRAR4FilterBenchmarks() {
    let fixture = Lazy { RAR4FilterFixture() }
    let configuration = Fixtures.configuration(forByteCount: 0x20000)
    register("RAR4 filter audio 128 KiB, 4 channels", configuration: configuration, fixture) { f in
        f.run(.audio, r0: 4, size: 0x20000)
    }
    register("RAR4 filter RGB 128 KiB, 1000 pixels a row", configuration: configuration, fixture) { f in
        f.run(.rgb, r0: 3003, size: 0x1FFFE)
    }
}
