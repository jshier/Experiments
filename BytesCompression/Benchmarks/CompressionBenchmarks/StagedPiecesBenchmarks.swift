import Benchmark
import Bytes
import BytesCompression
import BytesTestSupport
import Foundation
import RAR5TestArchives
import StuffItTestArchives

// The decoders that stage their input, fed it in pieces of 512 bytes and of 64 KB, as a pipeline or a small reader feeds them: what a call costs beside its symbols, which
// the rows above, whole streams in one call, don't show. Instructions and mallocs, held by `Thresholds/`.
//
// Inputs: the largest of each kind in `Tools/test-data`'s sets, their first megabyte (a cut stream is decoded as far as it goes). Missing ones aren't registered. Setup
// checks that the pieces give what the stream gives whole.

final class StagedPiecesFixture<Decoder: ByteTransform & ~Copyable> where Decoder.Failure == BytesError {
    struct Stream {
        var packed: [UInt8]
        /// The stream ends where `packed` does: its last piece says so.
        var isWhole: Bool
        var reset: (inout Decoder) -> Void

        init(_ packed: some Collection<UInt8>, reset: @escaping (inout Decoder) -> Void) {
            self.packed = Array(packed.prefix(1 << 20))
            isWhole = self.packed.count == packed.count
            self.reset = reset
        }
    }

    let streams: [Stream]
    var decoder: Decoder
    let output = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 64)

    init(_ decoder: consuming Decoder, _ streams: [Stream]) {
        self.decoder = decoder
        self.streams = streams
    }

    deinit { output.deallocate() }

    /// Decodes every stream in pieces of at most `pieceSize` bytes, `consume` given each output chunk; returns the bytes decoded.
    @inline(__always)
    func decode(pieceSize: Int, _ consume: (UnsafeRawBufferPointer) -> Void = { _ in }) -> Int {
        var produced = 0
        for stream in streams {
            stream.reset(&decoder)
            var offset = 0
            var status = TransformStatus.needsOutput
            while status != .finished {
                let end = min(offset + pieceSize, stream.packed.count)
                if status == .needsInput && offset == end { break } // A cut stream's end.
                var span = OutputRawSpan(buffer: output, initializedCount: 0)
                let progress = stream.packed.withUnsafeBytes { all in
                    // A failure traps: setup's check, before anything is measured.
                    try! decoder.transform(
                        RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: all[offset..<end])), into: &span,
                        flush: stream.isWhole && end == all.count ? .finish : .none
                    )
                }
                status = progress.status
                let count = span.finalize(for: output)
                consume(UnsafeRawBufferPointer(rebasing: output[..<count]))
                produced &+= count
                offset &+= progress.consumed
            }
        }
        return produced
    }

    func checksum(pieceSize: Int) -> UInt32 {
        var crc = CRC32()
        _ = decode(pieceSize: pieceSize) { crc.update(RawSpan(_unsafeBytes: $0)) }
        return crc.value
    }
}

private func sample(_ set: String, _ path: String) -> URL? {
    let url = TestData.directory(set: set).appending(path: path)
    return FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? url : nil
}

/// `Counts:Pieces_512_NAME` and `Counts:Pieces_65536_NAME`: a few milliseconds an iteration, half a second each.
private func registerPieces<Decoder: ByteTransform & SendableMetatype & ~Copyable>(
    _ name: String, _ make: @escaping () -> StagedPiecesFixture<Decoder>
) where Decoder.Failure == BytesError {
    let fixture = Lazy(make)
    let configuration = Benchmark.Configuration(
        metrics: [.instructions, .mallocCountTotal],
        warmupIterations: 1,
        maxDuration: .milliseconds(500),
        maxIterations: 20,
        thresholds: [.instructions: .init(relative: [.p90: 0.5]), .mallocCountTotal: .init(absolute: [.p90: 0])]
    )
    for pieceSize in [512, 1 << 16] {
        Benchmark("Counts:Pieces_\(pieceSize)_\(name)", configuration: configuration) { benchmark in
            let fixture = fixture.value
            for _ in benchmark.scaledIterations { blackHole(fixture.decode(pieceSize: pieceSize)) }
        } setup: {
            let fixture = fixture.value
            precondition(fixture.checksum(pieceSize: pieceSize) == fixture.checksum(pieceSize: .max >> 1), "\(name): pieces of \(pieceSize) bytes differ")
        }
    }
}

func registerStagedPiecesBenchmarks() {
    // RAR 2.9's LZ (1.8 MB of slides) and PPMd, RAR 2.0's audio (43 KB: 20 times over).
    let rar4: [(name: String, path: String, version: Int, count: Int)] = [
        ("RAR4", "libarchive-gcode/issue-262-c0_PowerPointSlides1.rar", 29, 1), ("RAR4_PPMd", "libarchive-test/test_read_format_rar_ppmd_lzss_conversion.rar", 29, 1),
        ("RAR4_audio20", "junrar/test/resources/com/github/junrar/audio/BoatModernEnglish-regular-unpack20.rar", 20, 20),
    ]
    for (name, path, version, count) in rar4 {
        guard let url = sample("rar-samples", path) else { continue }
        registerPieces(name) {
            let archive = RAR4Fixture(url, versions: [version])
            return StagedPiecesFixture(RAR4Decoder(), Array(repeating: archive.files[0], count: count).map { file in
                .init(archive.bytes[file.range]) { try! $0.reset(for: file.parameters, solid: false, decodedSize: file.unpackedSize) }
            })
        }
    }
    if let url = sample("rar-samples", "sharpcompress/Rar.issue1050.rar") {
        registerPieces("RAR5") {
            let archive = RAR5Fixture([url])
            // Its largest file.
            let file = archive.files.filter { !$0.solid }.max { $0.parts[0].range.count < $1.parts[0].range.count }!
            return StagedPiecesFixture(RAR5Decoder(), [.init(archive.volumes[0][file.parts[0].range]) {
                try! $0.reset(for: file.parameters, solid: false, decodedSize: file.unpackedSize)
            }])
        }
    }
    if let url = sample("native7z-speed", "large-ppmd.7z") {
        registerPieces("PPMd7z") {
            // One stream, right after the signature header; `7zz l -slt`: PPMD:o6:mem24.
            let bytes = try! Data(contentsOf: url, options: .alwaysMapped).dropFirst(32).prefix(2 << 20)
            return StagedPiecesFixture(PPMd7zDecoder(), [.init(bytes) { try! $0.reset(PPMd7zParameters(order: 6, memorySize: 1 << 24), decodedSize: nil) }])
        }
    }
    if let url = sample("nativezip-ppmd", "speed-o6-x5.zip") {
        registerPieces("PPMdZip") {
            // One entry, behind its local header: order 6, 16 MB.
            let bytes = try! Data(contentsOf: url, options: .alwaysMapped)
            let start = 30 + Int(bytes[26]) + Int(bytes[27]) << 8 + Int(bytes[28]) + Int(bytes[29]) << 8
            let parameters = try! PPMdZipParameters(zipHeader: [UInt8](bytes[start..<(start + PPMdZipParameters.zipHeaderSize)]).span.bytes)
            return StagedPiecesFixture(PPMdZipDecoder(), [.init(bytes.dropFirst(start + PPMdZipParameters.zipHeaderSize)) { try! $0.reset(parameters, decodedSize: nil) }])
        }
    }
    if StuffIt13Fixture.available {
        registerPieces("StuffIt13") {
            StagedPiecesFixture(StuffIt13Decoder(), StuffIt13Fixture(StuffIt13Fixture.largest)!.forks.map { fork in .init(fork.packed) { $0.reset(decodedSize: fork.size) } })
        }
    }
    if StuffItArsenicFixture.available {
        registerPieces("StuffItArsenic") {
            let fork = StuffItArsenicFixture(Array(StuffItArsenicFixture.largest.prefix(1)))!.forks[0]
            return StagedPiecesFixture(StuffItArsenicDecoder(), [.init(fork.packed) { $0.reset(decodedSize: fork.size) }])
        }
    }
    if StuffItBrimstoneFixture.available {
        registerPieces("StuffItBrimstone") {
            let stream = StuffItBrimstoneFixture()!, size = stream.decodedSize
            // 1.7 KB: 100 times over.
            return StagedPiecesFixture(StuffItBrimstoneDecoder(), Array(repeating: .init(stream.packed) { $0.reset(decodedSize: size) }, count: 100))
        }
    }
    if StuffItDarkhorseFixture.available {
        registerPieces("StuffItDarkhorse") {
            let stream = StuffItDarkhorseFixture()!, size = stream.decodedSize
            return StagedPiecesFixture(StuffItDarkhorseDecoder(), [.init(stream.packed) { $0.reset(decodedSize: size) }])
        }
    }
    if StuffItXBWTFixture<StuffItCyanideDecoder>.available {
        registerPieces("StuffItCyanide") {
            let stream = cyanideFixture(), size = stream.decodedSize
            return StagedPiecesFixture(StuffItCyanideDecoder(), [.init(stream.packed) { $0.reset(decodedSize: size) }])
        }
        registerPieces("StuffItIron") {
            let stream = ironFixture(), size = stream.decodedSize
            return StagedPiecesFixture(StuffItIronDecoder(), [.init(stream.packed) { $0.reset(decodedSize: size) }])
        }
    }
}
