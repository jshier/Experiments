import Bytes
import BytesCompression
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// A file's packed data in an unencrypted RAR5 archive, one volume or several, found by walking its headers (the
/// archive layer proper is NativeRar's).
struct RAR5TestEntry {
    /// A part of the packed data: a range of a volume's bytes, and for a part followed by another, the CRC-32 of its
    /// packed bytes (RAR5 records it in every part but the last).
    struct Piece {
        var volume: Int
        var range: Range<Int>
        var packedCRC: UInt32?
    }

    var name: String
    var pieces: [Piece]
    var unpackedSize: Int?
    var crc: UInt32?
    var blake2sp: [UInt8]?
    var method: Int
    var dictionarySize: Int
    var extendedDistances: Bool
    var solid: Bool
    var isDirectory: Bool
    var isEncrypted: Bool
    /// Continues from the previous volume, continues in the next.
    var splitBefore: Bool
    var splitAfter: Bool

    var isSplit: Bool { splitBefore || splitAfter }

    /// The files of volumes in order, each split file's parts joined into one entry with the last part's checksum, or
    /// `nil` if a part doesn't continue the file before it.
    static func joined(_ volumes: [[Self]]) -> [Self]? {
        var files: [Self] = []
        var open: Self?
        for volume in volumes {
            for entry in volume {
                if entry.splitBefore {
                    guard var file = open, file.name == entry.name else { return nil }
                    file.pieces[file.pieces.count - 1].packedCRC = file.crc
                    file.pieces += entry.pieces
                    file.crc = entry.crc
                    file.blake2sp = entry.blake2sp
                    file.splitAfter = entry.splitAfter
                    open = file
                } else {
                    guard open == nil else { return nil }
                    open = entry
                }
                if let file = open, !file.splitAfter {
                    files.append(file)
                    open = nil
                }
            }
        }
        return open == nil ? files : nil
    }

    /// Volumes of a multi-volume set in `directory`, grouped by name and ordered: `NAME.partN.rar`, or `NAME.rar`
    /// followed by `NAME.r00`, `NAME.r01`, ….
    static func volumeSets(_ files: [URL]) -> [[URL]] {
        var sets: [String: [(Int, URL)]] = [:]
        for file in files {
            let name = file.lastPathComponent.lowercased()
            let directory = file.deletingLastPathComponent().path(percentEncoded: false)
            if let match = name.wholeMatch(of: /(.+)\.part(\d+)\.rar/), let number = Int(match.2) {
                sets[directory + "/" + match.1 + ".part", default: []].append((number, file))
            } else if let match = name.wholeMatch(of: /(.+)\.r(\d\d)/), let number = Int(match.2) {
                sets[directory + "/" + match.1 + ".r", default: []].append((number + 1, file))
            } else if let match = name.wholeMatch(of: /(.+)\.rar/) {
                sets[directory + "/" + match.1 + ".r", default: []].append((0, file))
            }
        }
        return sets.values.filter { $0.count > 1 }.map { $0.sorted { $0.0 < $1.0 }.map(\.1) }
            .sorted { $0[0].path < $1[0].path }
    }

    /// The archive's file entries, or `nil` if it isn't RAR5, its headers are encrypted, or they don't parse.
    static func entries(_ bytes: [UInt8], volume: Int = 0) -> [Self]? {
        let signature: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        let limit = min(bytes.count &- 8, 4 << 20)
        guard limit >= 0, let start = (0...limit).first(where: { bytes[$0..<($0 + 8)].elementsEqual(signature) }) else {
            return nil
        }
        var position = start + 8
        func vint(_ position: inout Int) -> Int? {
            var value = 0, shift = 0
            while position >= 0, position < bytes.count, shift < 63 {
                let byte = bytes[position]
                position += 1
                value |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            return nil
        }
        func uint32(_ position: inout Int) -> UInt32? {
            guard position + 4 <= bytes.count else { return nil }
            defer { position += 4 }
            return (0..<4).reduce(0) { $0 | UInt32(bytes[position + $1]) << (8 * $1) }
        }
        var entries: [Self] = []
        while position + 7 <= bytes.count {
            position += 4
            guard let headerSize = vint(&position) else { return nil }
            let headerStart = position
            guard headerSize > 0, headerSize <= bytes.count - headerStart else { return nil }
            let headerEnd = headerStart + headerSize
            guard let type = vint(&position), let flags = vint(&position) else {
                return nil
            }
            let extraSize = flags & 1 != 0 ? vint(&position) ?? 0 : 0
            let dataSize = flags & 2 != 0 ? vint(&position) ?? 0 : 0
            guard dataSize <= bytes.count - headerEnd else { return nil }
            if type == 4 { return nil }
            if type == 5 { break }
            if type == 2 {
                guard let fileFlags = vint(&position), let unpacked = vint(&position), vint(&position) != nil else { return nil }
                if fileFlags & 2 != 0 { position += 4 }
                let crc = fileFlags & 4 != 0 ? uint32(&position) : nil
                guard let info = vint(&position), vint(&position) != nil, let nameLength = vint(&position),
                      nameLength <= headerEnd - position else { return nil }
                let name = String(decoding: bytes[position..<(position + nameLength)], as: UTF8.self)
                // The extra records: encryption (1), hash (2).
                var encrypted = false
                var blake: [UInt8]?
                guard extraSize <= headerSize else { return nil }
                var record = headerEnd - extraSize
                while record < headerEnd {
                    guard let size = vint(&record), size <= headerEnd - record else { return nil }
                    let next = record + size
                    var field = record
                    guard let recordType = vint(&field) else { return nil }
                    if recordType == 1 { encrypted = true }
                    if recordType == 2, vint(&field) == 0, field + 32 <= next { blake = Array(bytes[field..<(field + 32)]) }
                    record = next
                }
                let version = info & 0x3F
                var dictionary = 0x20000 << ((info >> 10) & (version == 0 ? 0x0F : 0x1F))
                if version == 1 { dictionary += dictionary / 32 * ((info >> 15) & 0x1F) }
                let dataStart = headerEnd
                entries.append(Self(
                    name: name, pieces: [Piece(volume: volume, range: dataStart..<(dataStart + dataSize))],
                    unpackedSize: fileFlags & 8 != 0 ? nil : unpacked, crc: crc, blake2sp: blake,
                    method: (info >> 7) & 7, dictionarySize: dictionary,
                    extendedDistances: version == 1 && info & 0x10_0000 == 0, solid: info & 0x40 != 0,
                    isDirectory: fileFlags & 1 != 0, isEncrypted: encrypted, splitBefore: flags & 0x08 != 0,
                    splitAfter: flags & 0x10 != 0
                ))
            }
            position = headerEnd + dataSize
        }
        return entries
    }
}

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
/// part's packed CRC.
func rar5Decode(_ volumes: [[UInt8]], _ entries: [RAR5TestEntry], chunk: Int, outputChunk: Int) -> [RAR5TestResult] {
    var decoder = RAR5Decoder()
    var results: [RAR5TestResult] = []
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: outputChunk, alignment: 16)
    defer { buffer.deallocate() }
    for entry in entries where !entry.isDirectory && entry.method != 0 {
        var crc = CRC32()
        var blake = BLAKE2sp()
        var produced = 0
        do throws(BytesError) {
            try decoder.start(
                dictionarySize: entry.dictionarySize, extendedDistances: entry.extendedDistances, solid: entry.solid,
                unpackedSize: entry.unpackedSize
            )
            var pieceIndex = 0
            var offset = entry.pieces[0].range.lowerBound
            var stalls = 0
            while !decoder.isFinished {
                let piece = entry.pieces[pieceIndex]
                let end = min(offset + chunk, piece.range.upperBound)
                let ended = pieceIndex == entry.pieces.count - 1 && end == piece.range.upperBound
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                let volume = volumes[piece.volume]
                let consumed = try volume.span.bytes.extracting(offset..<end).withUnsafeBytes { input throws(BytesError) in
                    try decoder.decode(RawSpan(_unsafeBytes: input), inputEnded: ended, into: &span)
                }
                let count = span.finalize(for: buffer)
                let output = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                if entry.crc != nil {
                    crc.update(output)
                } else if entry.blake2sp != nil {
                    blake.update(output)
                }
                produced += count
                offset += consumed
                if offset == piece.range.upperBound && pieceIndex + 1 < entry.pieces.count {
                    // The next volume's part.
                    pieceIndex += 1
                    offset = entry.pieces[pieceIndex].range.lowerBound
                }
                stalls = consumed == 0 && count == 0 ? stalls + 1 : 0
                guard stalls < 3 else { throw .insufficientData }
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
    /// those with a file over `fileLimit` bytes, encrypted, or split across volumes that aren't there.
    init(_ root: URL, archiveLimit: Int, fileLimit: Int) {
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
                  volumes, entries, fileLimit: fileLimit)
            counts["volume set", default: 0] += 1
        }
        for file in files where !inSets.contains(file) && size(file) <= archiveLimit {
            guard let bytes = try? Array(Data(contentsOf: file, options: .alwaysMapped)),
                  let entries = RAR5TestEntry.entries(bytes) else { continue }
            check(file.path(percentEncoded: false).dropFirst(rootPath.count), [bytes], entries, fileLimit: fileLimit)
        }
    }

    private mutating func check(_ name: Substring, _ volumes: [[UInt8]], _ entries: [RAR5TestEntry], fileLimit: Int) {
        let usable = entries.filter { !$0.isEncrypted && !$0.isSplit && $0.unpackedSize ?? 0 <= fileLimit }
        guard usable.count == entries.count else {
            counts["skipped archive", default: 0] += 1
            return
        }
        var results: [RAR5TestResult] = []
        seconds += ContinuousClock().measure {
            results = rar5Decode(volumes, usable, chunk: 1 << 20, outputChunk: 4 << 20)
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
                var output = [UInt8](repeating: 0xAA, count: count)
                source.withUnsafeBytes { input in
                    output.withUnsafeMutableBytes { destination in
                        // Unsafe: the filter's pointers. Safe: both buffers hold `count` bytes (none when 0: the
                        // filter touches nothing).
                        if let base = destination.baseAddress, let from = input.baseAddress {
                            unsafe RARFilters.delta(from, into: base, count: count, channels: channels)
                        }
                    }
                }
                #expect(output == expected, "channels \(channels), count \(count)")
            }
        }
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
    }

    /// The small archives' packed data cut at every point.
    @Test(.enabled(if: RAR5Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func truncatedEverywhere() throws {
        try RAR5DecoderTests.checkTruncations(cutsPerFile: .max)
    }
}
