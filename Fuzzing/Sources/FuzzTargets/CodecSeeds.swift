import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import CabinetTestArchives
import Foundation
import LHATestArchives
import PKZIPTestArchives
import RAR5TestArchives
import StuffItTestArchives

/// Small streams of every codec, from our encoders, the references', the tests', and the archives in TestData.
extension Codecs {
    /// Text, a mixture, runs, noise, and next to nothing.
    static let samples: [[UInt8]] = [
        SampleBytes.text(2500, seed: 1), SampleBytes.mixed(5000, seed: 2), [UInt8](repeating: 0x41, count: 3000) + SampleBytes.text(200, seed: 3), SampleBytes.random(300, seed: 4),
        SampleBytes.periodic(700, period: 7, seed: 5), Array("a".utf8),
    ]

    static func encoded(_ bytes: [UInt8], _ format: CompressionFormat) -> [UInt8] {
        guard var compressor = try? Compressor(for: format), let stream = try? compressor.compressAll(bytes.span.bytes) else { return [] }
        return stream
    }

    static func deflateSeeds(_ format: DeflateFormat, _ windowBits: Int32) -> [[UInt8]] {
        samples.flatMap { sample in
            [
                encoded(sample, .deflate(format, level: 1)), encoded(sample, .deflate(format, level: 6)),
                Zlib.compress(sample, windowBits: windowBits, strategy: Zlib.fixedStrategy), Zlib.compress(sample, windowBits: windowBits, level: 0),
            ].map { CodecHeader.bytes(size: sample.count) + $0 }
        }
    }

    static func appleSeeds(_ algorithm: AppleCompression.Algorithm, variant: Int = 0) -> [[UInt8]] {
        samples.map { CodecHeader.bytes(variant: variant, size: $0.count) + AppleCompression.encode($0, algorithm) }
    }

    // MARK: Archives' files

    /// The files of at most `most` bytes in some of TestData's folders whose names end in one of `suffixes`: every so many, so that there are at most `count`.
    static func files(_ folders: [String], _ suffixes: [String], most: Int = 48 << 10, count: Int = 60) -> [(name: String, bytes: [UInt8])] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        var urls: [URL] = []
        for folder in folders {
            let root = TestData.root.appending(path: folder)
            for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) ?? .init() {
                guard suffixes.isEmpty || suffixes.contains(where: { url.path.lowercased().hasSuffix($0) }), let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true, let size = values.fileSize, size > 0, size <= most else { continue }
                urls.append(url)
            }
        }
        urls.sort { $0.path < $1.path }
        return stride(from: 0, to: urls.count, by: max(1, (urls.count + count - 1) / count)).compactMap { index in
            guard let data = try? Data(contentsOf: urls[index]) else { return nil }
            return (urls[index].lastPathComponent, [UInt8](data))
        }
    }

    /// At most `count` of a kind, the smallest: archives of one tool all look the same.
    private static func varied(_ seeds: [(kind: Int, bytes: [UInt8])], count: Int = 6) -> [[UInt8]] {
        Dictionary(grouping: seeds, by: \.kind).sorted { $0.key < $1.key }.flatMap { $0.value.map(\.bytes).sorted { ($0.count, $0.lexicographicallyPrecedes($1) ? 0 : 1) < ($1.count, 1) }.prefix(count) }
    }

    static func stuffItCoding(_ variant: Int) -> StuffItCoding? {
        switch variant % 13 {
        case 0: .compress
        case 1: .huffman
        case 2: .fixedHuffman
        case 3: .lzah
        case 4: .mw
        case 5: .method13
        case 6: .arsenic
        case 7: .deflate
        case 8: .brimstone
        case 9: .cyanide
        case 10: .darkhorse
        case 11: .iron
        default: .compactPro(variant / 13 & 1 == 0 ? .lzh : .runs)
        }
    }

    static func stuffItSeeds() -> [[UInt8]] {
        let classic = [2: 0, 3: 1, 6: 2, 5: 3, 8: 4, 13: 5, 15: 6], x = [0: 8, 1: 9, 2: 10, 3: 7, 6: 11]
        var seeds: [(Int, [UInt8])] = []
        for (_, bytes) in files(["stuffit-samples"], [".sit", ".sitx", ".sea"], most: 200 << 10, count: 300) {
            for fork in (StuffItTestFork.classicForks(inFile: bytes) ?? []) + (StuffItTestFork.stuffIt5Forks(bytes) ?? []) where !fork.encrypted && fork.size > 0 && fork.range.count < 20000 {
                guard let variant = classic[fork.method], fork.range.upperBound <= bytes.count else { continue }
                seeds.append((variant, CodecHeader.bytes(variant: variant, size: fork.size) + bytes[fork.range]))
            }
            for stream in StuffItXTestStream.streams(bytes) ?? [] where stream.packed.count < 40000 && stream.encryption == nil {
                guard let variant = stream.compression.flatMap({ x[$0] }) else { continue }
                // (DEFLATE's window byte is the container's.)
                seeds.append((variant, CodecHeader.bytes(variant: variant, size: stream.size) + stream.packed.dropFirst(variant == 7 ? 1 : 0)))
            }
        }
        for sample in samples {
            seeds.append((12, CodecHeader.bytes(variant: 12, size: sample.count) + CompactProTestEncoder.lzh(CompactProTestEncoder.runs(sample))))
            seeds.append((25, CodecHeader.bytes(variant: 25, size: sample.count) + CompactProTestEncoder.runs(sample)))
        }
        return varied(seeds)
    }

    static let lhaCodings: [LHACoding] = [.lh1, .lh5, .lh6, .lh7, .lhx, .lhark, .lzs, .lz5]

    static func lhaSeeds() -> [[UInt8]] {
        let methods = ["-lh1-": 0, "-lh4-": 1, "-lh5-": 1, "-lh6-": 2, "-lh7-": 3, "-lhx-": 4, "-lzs-": 6, "-lz5-": 7]
        var seeds: [(Int, [UInt8])] = []
        for (_, bytes) in files(["lha-samples"], [".lzh", ".lzs", ".lha"], count: 200) {
            for file in LHATestFile.files(bytes) where file.size > 0 && file.range.upperBound <= bytes.count && file.range.count < 20000 {
                guard var variant = methods[file.method] else { continue }
                if file.isLHARK { variant = 5 }
                seeds.append((variant, CodecHeader.bytes(variant: variant, size: file.size) + bytes[file.range]))
            }
        }
        for sample in samples {
            for (variant, bits, window) in [(1, 4, 8192), (3, 5, 65536)] {
                for shape in LHATestEncoder.Shape.allCases {
                    var encoder = LHATestEncoder(offsetCountBits: bits)
                    encoder.blocks(LHATestEncoder.symbols(for: sample, window: window), blockSize: 300, shape: shape)
                    seeds.append((variant, CodecHeader.bytes(variant: variant, size: sample.count) + encoder.finished()))
                }
            }
        }
        return varied(seeds, count: 12)
    }

    static let pkzipCodings: [PKZIPCoding] = [
        .shrink, .reduce(level: 1), .reduce(level: 2), .reduce(level: 3), .reduce(level: 4), .implode(has8KWindow: false, hasLiteralTree: false), .implode(has8KWindow: true, hasLiteralTree: true),
        .implode(has8KWindow: true, hasLiteralTree: false), .implode(has8KWindow: false, hasLiteralTree: true, hasPKZIP101Lengths: true),
    ]

    /// Orders 2 to 33, and little memory: models start again soon.
    static func ppmdParameters(_ variant: Int) -> PPMd7zParameters { PPMd7zParameters(order: 2 + variant % 32, memorySize: variant < 128 ? 1 << 20 : 1 << 12) }

    static func ppmdSeeds() -> [[UInt8]] {
        // 7-Zip's archives: a coder's properties in the header, which isn't packed in small ones; its stream is behind the first 32 bytes.
        var seeds = files(["native7z-formats"], [".7z"]).compactMap { _, bytes -> [UInt8]? in
            guard let place = bytes.indices.first(where: { bytes[$0...].starts(with: [0x03, 0x04, 0x01, 0x05]) }), place + 9 <= bytes.count else { return nil }
            return CodecHeader.bytes(variant: Int(bytes[place + 4]) - 2, size: 100_000) + bytes[32..<min(place, 32 + 8000)]
        }
        // And noise: every byte decodes to something.
        seeds += [2, 6, 30, 130].map { CodecHeader.bytes(variant: $0, size: 4000) + [0] + SampleBytes.random(3000, seed: UInt64($0)) }
        return seeds
    }

    static func rarSeeds(isRAR5: Bool) -> [[UInt8]] {
        let versions = [15: 0, 20: 1, 26: 2, 29: 3, 36: 4]
        var seeds: [(Int, [UInt8])] = []
        for (_, bytes) in files(["rar-samples"], [".rar", ".cbr"], count: 400) {
            for entry in (isRAR5 ? RAR5TestEntry.entries(bytes) : RAR5TestEntry.rar4Entries(bytes)) ?? [] where entry.isCompressedFile && !entry.isEncrypted && !entry.isSplit && !entry.solid {
                guard let piece = entry.pieces.first, piece.range.upperBound <= bytes.count, piece.range.count < 20000 else { continue }
                let variant = isRAR5 ? (entry.extendedDistances ? 7 : 6) : versions[entry.unpackVersion].map { $0 | 0 }
                guard let variant else { continue }
                seeds.append((variant * 8 + entry.method % 8, CodecHeader.bytes(variant: variant, size: entry.unpackedSize) + bytes[piece.range]))
            }
        }
        return varied(seeds, count: 10)
    }

    static func cabinetSeeds() -> [[UInt8]] {
        samples.flatMap { sample -> [[UInt8]] in
            [
                (0, TestCabinet.Folder.stored(sample)), (1, .msZip(sample, sizes: [1000, 700])), (2 | 5 << 2, .quantum(sample, windowBits: 15)),
                (3, .lzx(sample, windowBits: 15, blockSize: 900, kinds: LZXTestStream.BlockKind.allCases)), (3 | 6 << 2, .lzx(sample, windowBits: 21)),
                (3 | 1 << 2, .lzx(sample, windowBits: 16, translationSize: 5000)),
            ].map { variant, folder in
                CodecHeader.bytes(variant: variant, size: sample.count) + folder.blocks.flatMap { block in
                    [UInt8(block.packed.count & 0xFF), UInt8(block.packed.count >> 8), UInt8(block.count & 0xFF), UInt8(block.count >> 8)] + block.packed
                }
            }
        }
    }
}
