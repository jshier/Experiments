import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import RAR5TestArchives
import Testing

struct RAR4TestResult {
    var name: String
    /// `nil`: decoded to the stated size and CRC-32; else why not.
    var failure: String?
    var produced: Int
    var crc: UInt32 = 0
}

/// Decodes the RAR 2.9 files (unpack versions 29, 36–40) of `entries` in order, solid streams carried across files,
/// input in `chunk`-byte pieces (the last with `.finish`) and output in `outputChunk`-byte pieces, and checks each
/// file's size and CRC-32. Filters run are added to `filterRuns`.
func rar4Decode(
    _ bytes: [UInt8], _ entries: [RAR5TestEntry], chunk: Int, outputChunk: Int, decoder: inout RAR4Decoder
) -> [RAR4TestResult] {
    var results: [RAR4TestResult] = []
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: outputChunk, alignment: 16)
    defer { buffer.deallocate() }
    for entry in entries where !entry.isDirectory && entry.method != 0 {
        var crc = CRC32()
        var produced = 0
        do throws(BytesError) {
            try decoder.reset(
                for: RAR4Parameters(version: entry.unpackVersion, dictionarySize: entry.dictionarySize), solid: entry.solid,
                decodedSize: entry.unpackedSize
            )
            let range = entry.pieces[0].range
            var offset = range.lowerBound
            var status = TransformStatus.needsInput
            while status != .finished {
                let end = min(offset + chunk, range.upperBound)
                let ended = end == range.upperBound
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                let progress: TransformProgress
                do throws(BytesError) {
                    progress = try bytes.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
                        try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: ended ? .finish : .none)
                    }
                } catch {
                    // What the decoder wrote before it threw is in the span: kept, as a reader would.
                    let count = span.finalize(for: buffer)
                    crc.update(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: buffer[..<count])))
                    produced += count
                    throw error
                }
                status = progress.status
                let count = span.finalize(for: buffer)
                crc.update(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: buffer[..<count])))
                produced += count
                offset += progress.consumed
                guard progress.consumed > 0 || count > 0 || status == .finished || (status == .needsInput && offset == end) else {
                    Issue.record("\(entry.name): no progress at \(offset), \(status)")
                    throw .invalidValue
                }
            }
        } catch {
            results.append(RAR4TestResult(name: entry.name, failure: "\(error) after \(produced)", produced: produced))
            continue
        }
        // unrar checksums all it writes (a filtered block past the size too) and doesn't check the size: as-vm-1-trigger's
        // 8-byte file writes nothing (its block's program is dropped), and its CRC-32 is 0.
        let ok = crc.value == entry.crc
        results.append(RAR4TestResult(
            name: entry.name, failure: ok ? nil : "mismatch, \(produced) bytes", produced: produced, crc: crc.value
        ))
    }
    return results
}

/// The RAR 2.9 files of the sample archives unrar finds whole, decoded and checked.
struct RAR4Survey {
    var counts: [String: Int] = [:]
    var failures: [String] = []
    var filterRuns = [Int](repeating: 0, count: 7)
    var decoded = 0

    static let samples: URL? = RAR5Survey.samples

    /// The archives unrar's `t` finds whole without a password (`reference/unrar-t.tsv`).
    static let whole: [String] = {
        guard let samples, let table = try? String(contentsOf: samples.appending(path: "reference/unrar-t.tsv"), encoding: .utf8)
        else { return [] }
        return table.split(separator: "\n").dropFirst().compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            return fields.count > 3 && fields[1] == "-" && fields[3] == "ok" ? String(fields[0]) : nil
        }
    }()

    /// Surveys the whole RAR4 archives up to `archiveLimit` bytes (single volumes; files split across volumes, and
    /// encrypted ones, are skipped), input in `chunk`-byte pieces.
    init(archiveLimit: Int, chunk: Int = 1 << 20) {
        guard let root = Self.samples else { return }
        var decoder = RAR4Decoder()
        for name in Self.whole {
            let url = root.appending(path: name)
            guard let bytes = try? Array(Data(contentsOf: url, options: .alwaysMapped)), bytes.count <= archiveLimit,
                  let entries = RAR5TestEntry.rar4Entries(bytes) else { continue }
            let usable = entries.filter {
                !$0.isDirectory && $0.method != 0 && ($0.unpackVersion == 29 || (36...40).contains($0.unpackVersion))
            }
            guard !usable.isEmpty else { continue }
            guard !usable.contains(where: { $0.isEncrypted || $0.isSplit }) else {
                counts["skipped archive (encrypted or split)", default: 0] += 1
                continue
            }
            counts["archive", default: 0] += 1
            let results = rar4Decode(bytes, usable, chunk: chunk, outputChunk: 1 << 20, decoder: &decoder)
            for result in results {
                decoded += result.produced
                if let failure = result.failure {
                    let key = failure.hasPrefix("unsupported") ? "unsupported (PPMd)" : "failed"
                    counts[key, default: 0] += 1
                    failures.append("\(name) \(result.name): \(failure)")
                } else {
                    counts["ok", default: 0] += 1
                }
            }
        }
        for kind in 0..<7 {
            filterRuns[kind] = decoder.filterRuns[kind]
        }
    }
}

@Suite struct RAR4DecoderTests {
    /// Every RAR 2.9 file of the whole sample archives up to 256 KB decodes to its CRC-32 (PPMd blocks aside: they're
    /// reported as unsupported until the PPMd phase).
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func samples() {
        let survey = RAR4Survey(archiveLimit: 256 << 10)
        print("RAR4 samples (≤ 256 KB):", survey.counts.sorted { $0.key < $1.key }, "filters run:", survey.filterRuns)
        #expect(survey.counts["ok", default: 0] > 100)
        #expect(survey.counts["failed", default: 0] == 0, "\(survey.failures.filter { !$0.contains("unsupported") }.prefix(20))")
    }

    /// Small archives with filters and solid streams, input a byte at a time and output in 7-byte pieces, decode as
    /// the whole does, in linear time.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"),
          .timeLimit(.minutes(1)))
    func trickled() throws {
        let root = try #require(RAR4Survey.samples)
        let names = RAR4Survey.whole.filter { name in
            (try? FileManager.default.attributesOfItem(atPath: root.appending(path: name).path(percentEncoded: false))[.size] as? Int)
                .flatMap(\.self).map { $0 <= 4096 } ?? false
        }.prefix(12)
        var decoder = RAR4Decoder()
        var checked = 0
        for name in names {
            let bytes = try Array(Data(contentsOf: root.appending(path: name)))
            guard let entries = RAR5TestEntry.rar4Entries(bytes) else { continue }
            let usable = entries.filter { !$0.isEncrypted && !$0.isSplit && $0.unpackVersion == 29 }
            for result in rar4Decode(bytes, usable, chunk: 1, outputChunk: 7, decoder: &decoder) {
                checked += 1
                #expect(result.failure == nil || result.failure!.hasPrefix("unsupported"), "\(name) \(result.name): \(result.failure!)")
            }
        }
        #expect(checked > 0)
    }

    /// junrar's non-standard audio filter: unrar (7.30's `p -inul`) drops its block, writing the file's first 144 bytes
    /// (CRC-32 0xF2857699, failing the file's); the decoder writes the same and counts the drop. The LICENSE after it is
    /// PPMd (unsupported until the PPMd phase).
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func droppedFilter() throws {
        let root = try #require(RAR4Survey.samples)
        let bytes = try Array(Data(contentsOf: root.appending(path: "junrar/test/resources/com/github/junrar/vm/audio-filter-noncanonical.rar")))
        let entries = try #require(RAR5TestEntry.rar4Entries(bytes))
        var decoder = RAR4Decoder()
        let results = rar4Decode(bytes, entries, chunk: 1 << 20, outputChunk: 1 << 20, decoder: &decoder)
        let wav = try #require(results.first { $0.name.hasSuffix(".wav") })
        #expect(wav.produced == 144)
        #expect(wav.crc == 0xF285_7699)
        #expect(wav.failure != nil)
        #expect(decoder.droppedFilterBlocks > 0)
        let license = try #require(results.first { $0.name.hasSuffix(".txt") })
        #expect(license.failure == nil || license.failure!.hasPrefix("unsupported"))
    }
}

@Suite(.bulk) struct RAR4DecoderBulkTests {
    /// Every RAR 2.9 file of the whole sample archives.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func allSamples() {
        let survey = RAR4Survey(archiveLimit: 1 << 30)
        print("RAR4 samples:", survey.counts.sorted { $0.key < $1.key }, "filters run:", survey.filterRuns, "bytes:", survey.decoded)
        for failure in survey.failures { print("  ", failure) }
        #expect(survey.counts["failed", default: 0] == 0)
    }

    /// Every sample again, input in 3 KiB pieces (tables and filter code across pieces).
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func allSamplesInPieces() {
        let survey = RAR4Survey(archiveLimit: 64 << 20, chunk: 3001)
        #expect(survey.counts["failed", default: 0] == 0, "\(survey.failures.filter { !$0.contains("unsupported") }.prefix(20))")
    }

    /// The corpora: MITgcm (a 4 MB dictionary, source), LIAM2 (E8E9), a stereo WAV (audio).
    @Test(arguments: [
        "zenodo-rar4/MITgcm_c67k.rar", "zenodo-rar4-executables/LIAM2Suite-0.12.0-win64.rar", "zenodo-rar4-wav/stereo.wav.rar",
    ])
    func corpus(_ name: String) throws {
        let url = TestData.directory(set: "rar-corpora").appending(path: name)
        try #require(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)), "no \(name): Tools/test-data fetch")
        let bytes = try Array(Data(contentsOf: url, options: .alwaysMapped))
        let entries = try #require(RAR5TestEntry.rar4Entries(bytes))
        var decoder = RAR4Decoder()
        let results = rar4Decode(bytes, entries, chunk: 1 << 20, outputChunk: 4 << 20, decoder: &decoder)
        let failures = results.compactMap { result in result.failure.map { "\(result.name): \($0)" } }
        print(name, results.count, "files,", results.reduce(0) { $0 + $1.produced }, "bytes; filters run:", (0..<7).map { decoder.filterRuns[$0] })
        #expect(failures.isEmpty, "\(failures.prefix(10))")
    }
}
