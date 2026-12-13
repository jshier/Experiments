import Bytes
import BytesCompression
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Foundation
import RAR5TestArchives
import Testing

enum RAR5TestOutcome: Equatable {
    case ok
    case mismatch
    /// Decoded, but the file has no checksum (unrar doesn't check the size either: libarchive's `bad_filter` and
    /// `loop_bug` declare sizes unrar writes none of, and it says "All OK").
    case unchecked
    case failed(String)
}

/// Decodes `entries` of `volumes` in order (solid streams carried across files, split files' parts across volumes),
/// input in `chunk`-byte pieces and output in `outputChunk`-byte pieces, and checks each file's checksum, and each
/// part's packed CRC. The last piece goes with `.finish`; without `finishes`, never (a file must end by itself: only one
/// with no packed data may then be given `.finish`, and a file needing it fails).
func rar5Decode(
    _ volumes: [[UInt8]], _ entries: [RAR5TestEntry], chunk: Int, outputChunk: Int, finishes: Bool = true
) -> [RAR5TestResult] {
    // RAR7's 6 GB dictionary is past the default limit.
    var decoder = RAR5Decoder(maximumDictionarySize: 64 << 30)
    var results: [RAR5TestResult] = []
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: outputChunk, alignment: 16)
    defer { buffer.deallocate() }
    for entry in entries where !entry.isDirectory && entry.method != 0 {
        var crc = CRC32()
        var blake = BLAKE2sp()
        var produced = 0
        do throws(BytesError) {
            try decoder.reset(for: RAR5Parameters(compressionInfo: entry.compressionInfo), solid: entry.solid, decodedSize: entry.unpackedSize)
            var pieceIndex = 0
            var offset = entry.pieces[0].range.lowerBound
            var status = TransformStatus.needsInput
            while status != .finished {
                let piece = entry.pieces[pieceIndex]
                let end = min(offset + chunk, piece.range.upperBound)
                let ended = pieceIndex == entry.pieces.count - 1 && end == piece.range.upperBound
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                let volume = volumes[piece.volume]
                let progress = try volume.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
                    try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: ended && (finishes || entry.pieces[0].range.isEmpty) ? .finish : .none)
                }
                status = progress.status
                if ended && status == .needsInput && offset + progress.consumed == end {
                    // All the data given, without `.finish`, and the file isn't done.
                    throw .insufficientData
                }
                let count = span.finalize(for: buffer)
                let output = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                if entry.crc != nil {
                    crc.update(output)
                } else if entry.blake2sp != nil {
                    blake.update(output)
                }
                produced += count
                offset += progress.consumed
                let tookAll = offset == end
                if offset == piece.range.upperBound && pieceIndex + 1 < entry.pieces.count {
                    // The next volume's part.
                    pieceIndex += 1
                    offset = entry.pieces[pieceIndex].range.lowerBound
                }
                // The progress rule: free room, so progress unless it needs input it has all taken.
                guard progress.consumed > 0 || count > 0 || status == .finished || (status == .needsInput && tookAll) else {
                    Issue.record("\(entry.name): no progress at \(offset), \(status)")
                    throw .invalidValue
                }
            }
        } catch {
            results.append(RAR5TestResult(name: entry.name, outcome: .failed("\(error) after \(produced)"), produced: produced))
            continue
        }
        guard entry.crc != nil || entry.blake2sp != nil else {
            results.append(RAR5TestResult(name: entry.name, outcome: .unchecked, produced: produced))
            continue
        }
        let piecesOK = entry.pieces.allSatisfy { piece in
            let volume = volumes[piece.volume]
            return piece.packedCRC.map { $0 == CRC32.checksum(volume.span.bytes.extracting(piece.range)) } ?? true
        }
        let sizeOK = piecesOK && entry.unpackedSize.map { $0 == produced } ?? true
        let crcOK = entry.crc.map { $0 == crc.value } ?? true
        let blakeOK = entry.blake2sp.map { $0.elementsEqual(blake.finalize().span.bytes.withUnsafeBytes { Array($0) }) } ?? true
        let outcome: RAR5TestOutcome = sizeOK && crcOK && blakeOK ? .ok : .mismatch
        results.append(RAR5TestResult(name: entry.name, outcome: outcome, produced: produced))
    }
    return results
}

struct RAR5TestResult {
    var name: String
    var outcome: RAR5TestOutcome
    var produced: Int
}

/// The RAR5 files of the sample archives, decoded and checked: their counts by outcome, the failures, and the bytes
/// decoded.
struct RAR5Survey {
    var counts: [String: Int] = [:]
    var failures: [String] = []
    var decoded = 0
    var seconds = 0.0

    /// The sample archives: `RAR_SAMPLES`, or the `rar-samples` set.
    static let samples: URL? = {
        let url = ProcessInfo.processInfo.environment["RAR_SAMPLES"].map { URL(filePath: $0) }
            ?? TestData.directory(set: "rar-samples")
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? url : nil
    }()

    /// Archives whose files unrar 7.3.2 also finds corrupt (`unrar t`: checksum error). (Until the sample set's
    /// manifest records unrar's verdict for every file.)
    static let knownCorrupt: Set<String> = [
        "/libarchive-test/test_read_format_rar5_failed_table_nonsolid.rar",
        "/libarchive-test/test_read_format_rar5_failed_table_solid.rar",
    ]

    /// Surveys the archives of `root` up to `archiveLimit` bytes (a multi-volume set's volumes together), skipping
    /// those with a file over `fileLimit` bytes, encrypted, or split across volumes that aren't there. Without
    /// `finishes`, every file must end without `.finish` (``rar5Decode(_:_:chunk:outputChunk:finishes:)``).
    init(_ root: URL, archiveLimit: Int, fileLimit: Int, finishes: Bool = true) {
        func size(_ file: URL) -> Int { (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap(\.self) ?? 0 }
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey])!
            .compactMap { $0 as? URL }
            .sorted { $0.path < $1.path }
        let sets = RAR5TestEntry.volumeSets(files)
        let inSets = Set(sets.joined())
        let rootPath = root.path(percentEncoded: false)
        for set in sets where set.reduce(0, { $0 + size($1) }) <= archiveLimit {
            let volumes = set.compactMap { try? Array(Data(contentsOf: $0, options: .alwaysMapped)) }
            let parsed = volumes.enumerated().map { RAR5TestEntry.entries($0.element, volume: $0.offset) }
            // RAR5 sets only (RAR4's come with its decoder).
            guard volumes.count == set.count, parsed.allSatisfy({ $0 != nil }) else { continue }
            guard let entries = RAR5TestEntry.joined(parsed.map { $0! }) else {
                counts["volume set that doesn't join", default: 0] += 1
                failures.append("\(set[0].path(percentEncoded: false).dropFirst(rootPath.count)): parts don't join")
                continue
            }
            check(set[0].path(percentEncoded: false).dropFirst(rootPath.count) + " (\(set.count) volumes)",
                  volumes, entries, fileLimit: fileLimit, finishes: finishes)
            counts["volume set", default: 0] += 1
        }
        for file in files where !inSets.contains(file) && size(file) <= archiveLimit {
            guard let bytes = try? Array(Data(contentsOf: file, options: .alwaysMapped)),
                  let entries = RAR5TestEntry.entries(bytes) else { continue }
            check(file.path(percentEncoded: false).dropFirst(rootPath.count), [bytes], entries, fileLimit: fileLimit, finishes: finishes)
        }
    }

    private mutating func check(_ name: Substring, _ volumes: [[UInt8]], _ entries: [RAR5TestEntry], fileLimit: Int, finishes: Bool) {
        let usable = entries.filter { !$0.isEncrypted && !$0.isSplit && $0.unpackedSize ?? 0 <= fileLimit }
        guard usable.count == entries.count else {
            counts["skipped archive", default: 0] += 1
            return
        }
        var results: [RAR5TestResult] = []
        seconds += ContinuousClock().measure {
            results = rar5Decode(volumes, usable, chunk: 1 << 20, outputChunk: 4 << 20, finishes: finishes)
        }.seconds
        for result in results {
            decoded += result.produced
            switch result.outcome {
            case .ok: counts["ok", default: 0] += 1
            case .unchecked: counts["unchecked", default: 0] += 1
            case _ where Self.knownCorrupt.contains(String(name)):
                counts["corrupt, as unrar finds", default: 0] += 1
            case .mismatch:
                counts["mismatch", default: 0] += 1
                failures.append("\(name) \(result.name): mismatch")
            case let .failed(error):
                counts["failed", default: 0] += 1
                failures.append("\(name) \(result.name): \(error)")
            }
        }
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

@Suite struct RAR5DecoderTests {
    /// Every RAR5 file of the samples up to 64 MB an archive and 1 GiB a file decodes to its checksum, input in 1 MiB
    /// pieces and output in 4 MiB.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func samples() throws {
        let survey = try RAR5Survey(#require(RAR5Survey.samples), archiveLimit: 64 << 20, fileLimit: 1 << 30)
        print("RAR5 samples:", survey.counts.sorted { $0.key < $1.key })
        #expect(survey.failures.isEmpty, "\(survey.failures.prefix(50).joined(separator: "\n"))")
        #expect(survey.counts["ok", default: 0] > 0)
    }

    /// Every file of the samples up to 64 MB an archive ends by itself, without `.finish` (but those with no packed
    /// data), decoding as it does with it: the stream's last block marks its end, as unrar's `Unpack5` reads it.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func samplesEndByThemselves() throws {
        let survey = try RAR5Survey(#require(RAR5Survey.samples), archiveLimit: 64 << 20, fileLimit: 1 << 30, finishes: false)
        #expect(survey.failures.isEmpty, "\(survey.failures.prefix(50).joined(separator: "\n"))")
        #expect(survey.counts["ok", default: 0] > 0)
    }

    /// Braid's packed data (4.2 MB) cut at every 64th of it, the input ended there: each cut throws (`insufficientData`
    /// for a cut block, `invalidValue` for tables cut short: the zeros after them can read as bad lengths) or ends with
    /// a wrong checksum, and never loops.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"),
          .timeLimit(.minutes(1)))
    func braidCut() throws {
        let (bytes, entry) = try Self.braid()
        let range = entry.pieces[0].range
        for cut in stride(from: range.lowerBound, to: range.upperBound, by: range.count / 64) {
            var cutEntry = entry
            cutEntry.pieces = [RAR5TestEntry.Piece(volume: 0, range: range.lowerBound..<cut)]
            let result = try #require(rar5Decode([bytes], [cutEntry], chunk: 1 << 20, outputChunk: 1 << 20).first)
            switch result.outcome {
            case .mismatch: break
            case let .failed(error):
                #expect(error.hasPrefix("insufficientData") || error.hasPrefix("invalidValue"), "cut at \(cut - range.lowerBound): \(error)")
            default: Issue.record("cut at \(cut - range.lowerBound): \(result.outcome)")
            }
        }
    }

    /// Braid decoded by `transform(_:appending:flush:)` (its packed data at once, `.finish`) is what pieces make.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func braidAppending() throws {
        let (bytes, entry) = try Self.braid()
        var decoder = RAR5Decoder()
        try decoder.reset(for: RAR5Parameters(compressionInfo: entry.compressionInfo), solid: false, decodedSize: entry.unpackedSize)
        var output: [UInt8] = []
        let progress = try decoder.transform(bytes.span.bytes.extracting(entry.pieces[0].range), appending: &output, flush: .finish)
        #expect(progress.status == .finished)
        #expect(progress.consumed == entry.pieces[0].range.count)
        #expect(output.count == entry.unpackedSize)
        #expect(CRC32.checksum(output.span.bytes) == entry.crc)
        #expect(rar5Decode([bytes], [entry], chunk: 4096, outputChunk: 1000).first?.outcome == .ok)
    }

    /// `RAR5Parameters(compressionInfo:)` reads every sample file header as the test's own parse (the formula NativeRar
    /// and the benchmarks used before it) does: dictionary and distance codes; past version 1, unsupported.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func parametersMatchTheHeaders() throws {
        let root = try #require(RAR5Survey.samples)
        var checked = 0
        for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
            guard let bytes = try? Array(Data(contentsOf: file, options: .alwaysMapped)), let entries = RAR5TestEntry.entries(bytes) else {
                continue
            }
            for entry in entries where !entry.isDirectory {
                let stated = RAR5Parameters.dictionarySize(compressionInfo: entry.compressionInfo)
                #expect(stated == UInt64(entry.dictionarySize), "\(file.lastPathComponent) \(entry.name)")
                guard entry.compressionInfo & 0x3F <= 1, stated <= 1 << 36 else {
                    #expect(throws: BytesError.unsupported) { _ = try RAR5Parameters(compressionInfo: entry.compressionInfo) }
                    continue
                }
                let parameters = try RAR5Parameters(compressionInfo: entry.compressionInfo)
                #expect(parameters.dictionarySize == entry.dictionarySize && (parameters.algorithm == .rar7) == entry.extendedDistances,
                        "\(file.lastPathComponent) \(entry.name)")
                checked += 1
            }
        }
        #expect(checked > 100)
        // Past version 1, and past 64 GiB (version 1's largest power, 2^48 with 31/32 more).
        #expect(throws: BytesError.unsupported) { _ = try RAR5Parameters(compressionInfo: 2) }
        #expect(throws: BytesError.unsupported) { _ = try RAR5Parameters(compressionInfo: 1 | 20 << 10) }
        #expect(try RAR5Parameters(compressionInfo: 1 | 19 << 10) == RAR5Parameters(dictionarySize: 1 << 36, algorithm: .rar7))
        #expect(try RAR5Parameters(compressionInfo: 1 | 0x10_0000) == RAR5Parameters(dictionarySize: 0x20000, algorithm: .rar5))
        #expect(RAR5Parameters.dictionarySize(compressionInfo: 1 | 31 << 10 | 31 << 15) == (0x20000 << 31) / 32 * 63)
    }

    static func braid() throws -> (bytes: [UInt8], entry: RAR5TestEntry) {
        let root = try #require(RAR5Survey.samples)
        let bytes = try Array(Data(contentsOf: root.appending(path: "sharpcompress/Rar.issue1050.rar")))
        let entries = try #require(RAR5TestEntry.entries(bytes))
        return try (bytes, #require(entries.first { !$0.isDirectory && $0.method != 0 }))
    }

    /// Small archives unrar finds whole, covering every filter (delta, E8, E8E9, ARM), solid streams, and tables
    /// decoded as unrar does for any lengths.
    static let small = [
        "junrar/test/resources/com/github/junrar/rar5filters/rar5-delta.rar",
        "junrar/test/resources/com/github/junrar/rar5filters/rar5-e8.rar",
        "junrar/test/resources/com/github/junrar/rar5filters/rar5-e8e9.rar",
        "libarchive-test/test_read_format_rar5_arm.rar",
        "libarchive-test/test_read_format_rar5_multiple_files_solid.rar",
        "libarchive-test/test_read_format_rar5_bad_tables.rar",
        "sharpcompress/Rar5.solid.rar",
    ]

    static func smallArchives() throws -> [(name: String, bytes: [UInt8], entries: [RAR5TestEntry])] {
        let root = try #require(RAR5Survey.samples)
        return try small.map { name in
            let bytes = try Array(Data(contentsOf: root.appending(path: name)))
            return try (name, bytes, #require(RAR5TestEntry.entries(bytes), "\(name)"))
        }
    }

    /// Input a byte at a time and output in 7-byte pieces decode as the whole does, in linear time (a re-scan per
    /// call would be quadratic).
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"),
          .timeLimit(.minutes(1)))
    func trickled() throws {
        for archive in try Self.smallArchives() {
            let results = rar5Decode([archive.bytes], archive.entries, chunk: 1, outputChunk: 7)
            #expect(!results.isEmpty, "\(archive.name)")
            for result in results {
                // (bad_tables has no checksum.)
                #expect(result.outcome == .ok || result.outcome == .unchecked, "\(archive.name) \(result.name): \(result.outcome)")
            }
        }
    }

    /// Packed data cut at about 60 points a file and in its last 16 bytes (every point in the bulk set).
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func truncated() throws {
        try Self.checkTruncations(cutsPerFile: 60)
    }

    /// Packed data cut, the input ended there: each file throws or finishes with a wrong checksum, never traps. Only a
    /// cut in the last 2 bytes may still decode whole: decoding stops at the file's size (as unrar's), and those bytes
    /// can hold only bits past the last symbol.
    static func checkTruncations(cutsPerFile: Int) throws {
        for archive in try smallArchives() {
            for (index, entry) in archive.entries.enumerated() where !entry.isDirectory && entry.method != 0 {
                let range = entry.pieces[0].range
                let step = max(1, range.count / cutsPerFile)
                // Solid files need the files before them: decode those whole, then the cut file.
                let before = archive.entries[..<index].filter { entry.solid && !$0.isDirectory && $0.method != 0 }
                let cuts = Set(stride(from: range.lowerBound, to: range.upperBound, by: step))
                    .union(max(range.lowerBound, range.upperBound - 16)..<range.upperBound)
                for cut in cuts.sorted() {
                    var cutEntry = entry
                    cutEntry.pieces = [RAR5TestEntry.Piece(volume: 0, range: range.lowerBound..<cut)]
                    let results = rar5Decode([archive.bytes], before + [cutEntry], chunk: 4096, outputChunk: 4096)
                    #expect(results.last?.outcome != .ok || range.upperBound - cut <= 2,
                            "\(archive.name) \(entry.name) cut at \(cut - range.lowerBound) of \(range.count)")
                }
            }
        }
    }
}

@Suite struct RARFilterTests {
    /// The delta filter against a byte-at-a-time reference: every channel count it takes (1–32), lengths around the
    /// vector path's 16-row steps and channel remainders.
    @Test func deltaMatchesReference() {
        var random = SplitMix64(seed: 0xDE17A)
        for channels in 1...32 {
            for count in [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 100, 255, 256, 257, 1000, 4099] + [16 * channels - 1, 16 * channels, 16 * channels + 1, 32 * channels + channels / 2] {
                let source = random.bytes(count)
                var expected = [UInt8](repeating: 0, count: count)
                var position = 0
                for channel in 0..<channels {
                    var previous: UInt8 = 0
                    for target in stride(from: channel, to: count, by: channels) {
                        previous &-= source[position]
                        expected[target] = previous
                        position += 1
                    }
                }
                // The block, then room for the output after it (RAR 2.9's layout).
                var memory = source + [UInt8](repeating: 0xAA, count: count)
                var elements = memory.mutableSpan
                var span = elements.mutableBytes
                RARFilters.delta(&span, count: count, outputAt: count, channels: channels)
                #expect(memory[count...].elementsEqual(expected), "channels \(channels), count \(count)")
            }
        }
    }

    /// The filters' memory carries its size, and a block or output past it traps (a precondition: `SIGTRAP`, not an
    /// out-of-bounds access's `SIGBUS`/`SIGSEGV`) before the filter touches anything; exactly fitting runs.
    @Test func filtersCheckTheirMemory() async {
        await #expect(processExitsWith: .success) {
            var memory = [UInt8](repeating: 0, count: 64)
            var elements = memory.mutableSpan
            var span = elements.mutableBytes
            RARFilters.delta(&span, count: 32, outputAt: 32, channels: 3)
            RARFilters.delta(&span, count: 0, outputAt: 0, channels: 1)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            var memory = [UInt8](repeating: 0, count: 64)
            var elements = memory.mutableSpan
            var span = elements.mutableBytes
            RARFilters.delta(&span, count: 32, outputAt: 33, channels: 3)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            var memory = [UInt8](repeating: 0, count: 64)
            var elements = memory.mutableSpan
            var span = elements.mutableBytes
            RARFilters.delta(&span, count: 33, outputAt: 32, channels: 3)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            // RarVM's memory is `filterMemorySize` + 4 bytes; one short traps, whatever the block's size.
            var memory = [UInt8](repeating: 0, count: 0x40000 + 3)
            var elements = memory.mutableSpan
            var span = elements.mutableBytes
            _ = RAR4Decoder.runFilter(.e8, memory: &span, r0: 0, r1: 0, r4: 16, r6: 0)
        }
    }
}

/// Decodes `entry` from its packed data cut to `cut` bytes, in pieces from `random` (or whole), output in `outputChunk`
/// pieces: everything written (kept when it throws) and whether it finished.
private func decodeCutOutput(
    _ bytes: [UInt8], _ entry: RAR5TestEntry, cut: Int, random: inout SplitMix64?, outputChunk: Int, decoder: inout RAR5Decoder
) -> (output: [UInt8], finished: Bool, error: BytesError?) {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: outputChunk, alignment: 16)
    defer { buffer.deallocate() }
    var output: [UInt8] = []
    do throws(BytesError) {
        try decoder.reset(for: RAR5Parameters(compressionInfo: entry.compressionInfo), solid: false, decodedSize: entry.unpackedSize)
        let start = entry.pieces[0].range.lowerBound, end = start + cut
        var offset = start
        var status = TransformStatus.needsInput
        var rounds = 0
        while status != .finished {
            let piece = random.map { _ in Int(random!.next() % 300) + 1 } ?? cut
            let pieceEnd = min(offset + piece, end)
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            let progress: TransformProgress
            do throws(BytesError) {
                progress = try bytes.span.bytes.extracting(offset..<pieceEnd).withUnsafeBytes { input throws(BytesError) in
                    try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: pieceEnd == end ? .finish : .none)
                }
            } catch {
                output += buffer[..<span.finalize(for: buffer)]
                throw error
            }
            output += buffer[..<span.finalize(for: buffer)]
            offset += progress.consumed
            status = progress.status
            rounds += 1
            guard rounds < 1_000_000 else { return (output, false, nil) }
        }
        return (output, true, nil)
    } catch {
        return (output, false, error)
    }
}

extension RAR5DecoderTests {
    /// Truncated streams decode the same whole and in random pieces, and with output in small pieces (calls with no
    /// new input after the input's end, which compact the staging area): a reader past the data reads zeros, never
    /// what the staging area held before it moved (RAR4's `truncatedWholeAndInPieces`).
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func truncatedWholeAndInPieces() throws {
        // Files up to 8 MiB decoded here (Rar.issue1050's showed it); every file and more cuts in the bulk set.
        let files = try Self.truncatedSweep(maximumUnpacked: 8 << 20, randomCuts: 4, endCuts: 4)
        #expect(files > 0)
    }

    /// Up to 8 files with more than 140 KB packed, cut at `randomCuts` points past the staging area's middle (where it
    /// compacts) and in the last `endCuts` bytes (a symbol read past the data is written out only when it ends the
    /// file: otherwise the next symbol's check throws first); each cut decoded whole, in pieces, and with small output.
    static func truncatedSweep(maximumUnpacked: Int, randomCuts: Int, endCuts: Int) throws -> Int {
        let root = try #require(RAR5Survey.samples)
        var decoder = RAR5Decoder()
        var files = 0
        for name in RAR4Survey.whole where files < 8 {
            guard let bytes = try? Array(Data(contentsOf: root.appending(path: name))), bytes.count <= 4 << 20,
                  let entries = RAR5TestEntry.entries(bytes),
                  let entry = entries.first(where: {
                      !$0.isDirectory && $0.method != 0 && !$0.isEncrypted && !$0.isSplit && !$0.solid
                          && $0.pieces[0].range.count > 140_000 && ($0.unpackedSize ?? .max) <= maximumUnpacked
                  }) else { continue }
            let packed = entry.pieces[0].range.count
            files += 1
            var seed = SplitMix64(seed: UInt64(packed))
            for cut in (0..<randomCuts).map({ _ in 135_000 + Int(seed.next() % UInt64(packed - 135_000)) }) + ((packed - endCuts)..<packed) {
                var whole: SplitMix64? = nil
                var pieces: SplitMix64? = SplitMix64(seed: UInt64(cut))
                let a = decodeCutOutput(bytes, entry, cut: cut, random: &whole, outputChunk: 4096, decoder: &decoder)
                let b = decodeCutOutput(bytes, entry, cut: cut, random: &pieces, outputChunk: 4096, decoder: &decoder)
                let c = decodeCutOutput(bytes, entry, cut: cut, random: &whole, outputChunk: 251, decoder: &decoder)
                for (other, how) in [(b, "in pieces"), (c, "with small output")] {
                    #expect(a.output == other.output && a.finished == other.finished && a.error == other.error, "\(name) cut at \(cut), \(how): \(a.output.count) and \(other.output.count) bytes, finished \(a.finished) and \(other.finished), \(String(describing: a.error)) and \(String(describing: other.error)), first difference at \(zip(a.output, other.output).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1)")
                }
            }
        }
        print("RAR5 truncated whole and in pieces: \(files) files")
        return files
    }
}

@Suite(.bulk) struct RAR5DecoderBulkTests {
    /// Every RAR5 file of the samples, the largest archives (DEF CON 33's, to 1.5 GB) and files (rar7-md6g's 4.5 GB of
    /// zeros through a 6 GB dictionary) included.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func allSamples() throws {
        let survey = try RAR5Survey(#require(RAR5Survey.samples), archiveLimit: .max, fileLimit: .max)
        print("RAR5 all samples:", survey.counts.sorted { $0.key < $1.key },
              "\(survey.decoded >> 20) MiB in \(survey.seconds) s")
        #expect(survey.failures.isEmpty, "\(survey.failures.prefix(50).joined(separator: "\n"))")
        let ended = RAR5Survey(RAR5Survey.samples!, archiveLimit: .max, fileLimit: .max, finishes: false)
        #expect(ended.failures.isEmpty, "without .finish: \(ended.failures.prefix(50).joined(separator: "\n"))")
    }

    /// The small archives' packed data cut at every point.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func truncatedEverywhere() throws {
        try RAR5DecoderTests.checkTruncations(cutsPerFile: .max)
    }

    /// Every file of the fast set's sweep (to 4 MB archives, whatever they decode to), more cuts.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func truncatedWholeAndInPieces() throws {
        #expect(try RAR5DecoderTests.truncatedSweep(maximumUnpacked: .max, randomCuts: 20, endCuts: 16) > 0)
    }
}
