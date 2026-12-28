import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import RAR5TestArchives
import Testing

/// RAR 2.9's PPMd blocks (`RAR4Decoder+PPMd.swift`).
@Suite struct RAR4PPMdTests {
    static let junrar = RAR4Survey.samples?.appending(path: "junrar/test/resources/com/github/junrar/ppm")

    static func archive(_ path: String) -> (bytes: [UInt8], entries: [RAR5TestEntry])? {
        guard let root = RAR4Survey.samples, let bytes = try? Array(Data(contentsOf: root.appending(path: path))),
              let entries = RAR5TestEntry.rar4Entries(bytes) else { return nil }
        return (bytes, entries.filter { $0.isCompressedFile && !$0.isEncrypted && !$0.isSplit })
    }

    /// Whether an entry's packed data starts with a PPMd block (its first byte's top bit; a solid file continuing its
    /// stream's tables doesn't count).
    static func startsWithPPMd(_ bytes: [UInt8], _ entry: RAR5TestEntry) -> Bool {
        let range = entry.pieces[0].range
        return !range.isEmpty && bytes[range.lowerBound] & 0x80 != 0 && !entry.solid
    }

    /// Every PPMd file of the whole samples up to 4 MB (unrar's `t` finds them whole) decodes to its CRC-32, solid
    /// streams in order.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func samples() throws {
        let root = try #require(RAR4Survey.samples)
        var checked = 0
        var solidChecked = 0
        var decoder = RAR4Decoder()
        for name in RAR4Survey.whole {
            guard let bytes = try? Array(Data(contentsOf: root.appending(path: name))), bytes.count <= 4 << 20,
                  let entries = RAR5TestEntry.rar4Entries(bytes) else { continue }
            let usable = entries.filter {
                $0.isCompressedFile && ($0.unpackVersion == 29 || (36...40).contains($0.unpackVersion))
            }
            guard !usable.isEmpty, !usable.contains(where: { $0.isEncrypted || $0.isSplit }),
                  usable.contains(where: { Self.startsWithPPMd(bytes, $0) }) else { continue }
            let ppmd = Set(usable.filter { Self.startsWithPPMd(bytes, $0) }.map(\.name))
            let solid = Set(usable.filter(\.solid).map(\.name))
            // Every file of the archive: a solid file after a PPMd one continues its model, or its stream.
            for result in rar4Decode(bytes, usable, chunk: 1 << 20, outputChunk: 1 << 20, decoder: &decoder) {
                if ppmd.contains(result.name) { checked += 1 }
                if solid.contains(result.name) { solidChecked += 1 }
                #expect(result.failure == nil, "\(name) \(result.name): \(result.failure!)")
            }
        }
        print("RAR4 PPMd sample files:", checked, "solid files in their archives:", solidChecked)
        #expect(checked > 20)
        #expect(solidChecked > 0)
    }

    /// junrar's legitimate PPMd fixtures decode to their expected bytes.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"),
          arguments: ["legit-maxmb63", "preserved-maxmb0"])
    func junrarExpected(_ name: String) throws {
        let (bytes, entries) = try #require(Self.archive("junrar/test/resources/com/github/junrar/ppm/\(name).rar"))
        let expected = try Array(Data(contentsOf: #require(Self.junrar).appending(path: "\(name)-expected.bin")))
        var decoder = RAR4Decoder()
        let results = rar4Decode(bytes, entries, chunk: 1 << 20, outputChunk: 1 << 20, decoder: &decoder)
        #expect(results.allSatisfy { $0.failure == nil }, "\(results.map { "\($0.name): \($0.failure ?? "ok")" })")
        #expect(results.reduce(0) { $0 + $1.produced } == expected.count)
    }

    /// junrar's hostile PPMd fixtures end (an error or a mismatch), without a trap or a hang.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"),
          .timeLimit(.minutes(1)),
          arguments: ["hostile-ppm-ps-count", "hostile-maxmb255", "hostile-ppm-ps-collect", "hostile-ppm-decodechar", "hostile-ppm-ps-mask"])
    func junrarHostile(_ name: String) throws {
        let (bytes, entries) = try #require(Self.archive("junrar/test/resources/com/github/junrar/ppm/\(name).rar"))
        var decoder = RAR4Decoder()
        let results = rar4Decode(bytes, entries, chunk: 1 << 20, outputChunk: 1 << 20, decoder: &decoder)
        #expect(!results.isEmpty)
        print(name, results.map { "\($0.name): \($0.failure ?? "ok")" })
    }

    /// A small PPMd file (unarr's lipsum), whole and with its input in random pieces and output in odd ones: the same
    /// bytes; cut with `.finish`, here and there and close to its end (at every byte in the bulk set): an error or a short file, never a trap or a hang.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"), .timeLimit(.minutes(1)))
    func piecesAndCuts() throws {
        let (bytes, entries) = try #require(Self.archive("unarr/lipsum_rar4_ppmd.rar"))
        let entry = try #require(entries.first { Self.startsWithPPMd(bytes, $0) })
        var decoder = RAR4Decoder()
        let whole = try decode(bytes, entry, pieces: [entry.pieces[0].range.count], decoder: &decoder)
        #expect(CRC32.checksum(whole.span.bytes) == entry.crc)
        var random = SplitMix64(seed: 29)
        for _ in 0..<8 {
            var pieces: [Int] = []
            var left = entry.pieces[0].range.count
            while left > 0 {
                let piece = min(left, Int.random(in: 1...700, using: &random))
                pieces.append(piece)
                left -= piece
            }
            #expect(try decode(bytes, entry, pieces: pieces, outputChunk: Int.random(in: 1...97, using: &random), decoder: &decoder) == whole)
        }
        let count = entry.pieces[0].range.count
        decodeCut(Array(0..<min(16, count)) + stride(from: 16, to: count, by: 61) + (max(count - 16, 0)..<count), bytes, entry, &decoder)
    }

    /// Decodes what comes before each of `cuts`, whatever comes of it.
    func decodeCut(_ cuts: [Int], _ bytes: [UInt8], _ entry: RAR5TestEntry, _ decoder: inout RAR4Decoder) {
        let range = entry.pieces[0].range
        for cut in cuts {
            var truncated = entry
            truncated.pieces[0].range = range.lowerBound..<(range.lowerBound + cut)
            _ = try? decode(bytes, truncated, pieces: [cut], decoder: &decoder)
        }
    }

    /// A model larger than the decoder's limit fails with `limitExceeded`.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func modelLimit() throws {
        let (bytes, entries) = try #require(Self.archive("unarr/lipsum_rar4_ppmd.rar"))
        let entry = try #require(entries.first { Self.startsWithPPMd(bytes, $0) })
        // The block's flags (reset) and MaxMB: the model's size in MiB, less 1.
        let start = entry.pieces[0].range.lowerBound
        #expect(bytes[start] & 0x20 != 0)
        let model = (Int(bytes[start + 1]) + 1) << 20
        var limited = RAR4Decoder(maximumPPMdMemory: model - 1)
        // A `do`/`catch`, not `#expect(throws:)`: a closure capturing the `~Copyable` decoder `inout` crashes Swift 6.4.4's
        // move-only checker.
        var error: BytesError?
        do throws(BytesError) {
            _ = try decode(bytes, entry, pieces: [entry.pieces[0].range.count], decoder: &limited)
        } catch let thrown {
            error = thrown
        }
        #expect(error == .limitExceeded)
        var exact = RAR4Decoder(maximumPPMdMemory: model)
        let output = try decode(bytes, entry, pieces: [entry.pieces[0].range.count], decoder: &exact)
        #expect(CRC32.checksum(output.span.bytes) == entry.crc)
    }

    /// The PPMd limit is the stream's, given at its reset: one decoder refuses a model past it (saying what it asked
    /// for), decodes it under a larger one without making its window again, frees a kept model larger than a later
    /// stream's limit, keeps the limit through `reset()`, and clamps it to the decoder's own maximum.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func perStreamLimit() throws {
        let (bytes, entries) = try #require(Self.archive("unarr/lipsum_rar4_ppmd.rar"))
        let entry = try #require(entries.first { Self.startsWithPPMd(bytes, $0) })
        let model = (Int(bytes[entry.pieces[0].range.lowerBound + 1]) + 1) << 20
        let smaller = model - (1 << 20)
        let parameters = RAR4Parameters(version: entry.unpackVersion, dictionarySize: entry.dictionarySize)
        var decoder = RAR4Decoder()
        var error: BytesError?
        do throws(BytesError) {
            _ = try decode(bytes, entry, pieces: [entry.pieces[0].range.count], limit: smaller, decoder: &decoder)
        } catch let thrown {
            error = thrown
        }
        #expect(error == .limitExceeded)
        #expect(decoder.requestedPPMdMemory == model && decoder.ppmdLimit == smaller)
        let window = decoder.heldWindowBytes
        #expect(decoder.heldModelBytes == 0)
        let output = try decode(bytes, entry, pieces: [entry.pieces[0].range.count], limit: model, decoder: &decoder)
        #expect(CRC32.checksum(output.span.bytes) == entry.crc)
        #expect(decoder.requestedPPMdMemory == 0 && decoder.heldWindowBytes == window && decoder.heldModelBytes >= model)
        // A later stream with a smaller limit: the kept model goes at its reset; one as large keeps it.
        try decoder.reset(for: parameters, solid: false, decodedSize: entry.unpackedSize, maximumPPMdMemory: model)
        #expect(decoder.heldModelBytes >= model)
        try decoder.reset(for: parameters, solid: false, decodedSize: entry.unpackedSize, maximumPPMdMemory: smaller)
        #expect(decoder.heldModelBytes == 0 && decoder.heldWindowBytes == window)
        // `reset()` repeats the stream's limit; a solid file continues it; a limit past the maximum is the maximum.
        decoder.reset()
        #expect(decoder.ppmdLimit == smaller)
        try decoder.reset(for: parameters, solid: true, decodedSize: entry.unpackedSize, maximumPPMdMemory: model)
        #expect(decoder.ppmdLimit == smaller)
        try decoder.reset(for: parameters, solid: false, decodedSize: entry.unpackedSize, maximumPPMdMemory: .max)
        #expect(decoder.ppmdLimit == decoder.maximumPPMdMemory)
        try decoder.reset(for: parameters, solid: false, decodedSize: entry.unpackedSize)
        #expect(decoder.ppmdLimit == decoder.maximumPPMdMemory)
    }

    /// One file's bytes, its input in `pieces` (the last with `.finish`), output in `outputChunk`-byte pieces.
    func decode(
        _ bytes: [UInt8], _ entry: RAR5TestEntry, pieces: [Int], outputChunk: Int = 1 << 16, limit: Int? = nil,
        decoder: inout RAR4Decoder
    ) throws(BytesError) -> [UInt8] {
        try decoder.reset(
            for: RAR4Parameters(version: entry.unpackVersion, dictionarySize: entry.dictionarySize), solid: false,
            decodedSize: entry.unpackedSize, maximumPPMdMemory: limit
        )
        var output: [UInt8] = []
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: outputChunk, alignment: 16)
        defer { buffer.deallocate() }
        var offset = entry.pieces[0].range.lowerBound
        var piece = 0
        var end = offset + (pieces.first ?? 0)
        var status = TransformStatus.needsInput
        var stalls = 0
        while status != .finished {
            let ended = piece >= pieces.count - 1
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            let progress = try bytes.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
                try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: ended ? .finish : .none)
            }
            let count = span.finalize(for: buffer)
            output.append(contentsOf: buffer[..<count])
            status = progress.status
            offset += progress.consumed
            if status == .needsInput && offset == end && !ended {
                piece += 1
                end += pieces[piece]
            }
            stalls = progress.consumed == 0 && progress.produced == 0 ? stalls + 1 : 0
            guard stalls < 3 else { throw .invalidValue }
        }
        return output
    }
}

@Suite(.bulk) struct RAR4PPMdBulkTests {
    /// unarr's lipsum, cut at every byte: an error or a short file, never a trap or a hang.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func everyCut() throws {
        let (bytes, entries) = try #require(RAR4PPMdTests.archive("unarr/lipsum_rar4_ppmd.rar"))
        let entry = try #require(entries.first { RAR4PPMdTests.startsWithPPMd(bytes, $0) })
        var decoder = RAR4Decoder()
        RAR4PPMdTests().decodeCut(Array(0..<entry.pieces[0].range.count), bytes, entry, &decoder)
    }

    /// zenodo's S3 (2,051 of its 3,455 files start with PPMd blocks): every file decodes to its CRC-32. Its larger
    /// streams reach contexts of 16 states and more, masked (the model's vector paths).
    @Test func s3() throws {
        let url = TestData.directory(set: "rar-corpora").appending(path: "zenodo-rar4-ppmd/S3.rar")
        try #require(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)), "no S3.rar: Tools/test-data fetch")
        let bytes = try Array(Data(contentsOf: url, options: .alwaysMapped))
        let entries = try #require(RAR5TestEntry.rar4Entries(bytes)).filter(\.isCompressedFile)
        var decoder = RAR4Decoder()
        let results = rar4Decode(bytes, entries, chunk: 1 << 20, outputChunk: 4 << 20, decoder: &decoder)
        let failures = results.compactMap { result in result.failure.map { "\(result.name): \($0)" } }
        #expect(failures.isEmpty, "\(failures.count) failures: \(failures.prefix(10))")
    }
}
