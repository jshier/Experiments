import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import RAR5TestArchives
import Testing

/// Decodes `entry` from its packed data cut to `cut` bytes, input ended there: whether it finished (`nil`: it threw).
private func decodeCut(_ bytes: [UInt8], _ entry: RAR5TestEntry, cut: Int, decoder: inout RAR4Decoder) -> Bool? {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 16)
    defer { buffer.deallocate() }
    do throws(BytesError) {
        try decoder.reset(
            for: RAR4Parameters(version: entry.unpackVersion, dictionarySize: entry.dictionarySize), solid: false,
            decodedSize: entry.unpackedSize
        )
        let start = entry.pieces[0].range.lowerBound
        var offset = start
        var status = TransformStatus.needsOutput
        var rounds = 0
        while status != .finished {
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            let progress = try bytes.span.bytes.extracting(offset..<(start + cut)).withUnsafeBytes { input throws(BytesError) in
                try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
            }
            _ = span.finalize(for: buffer)
            offset += progress.consumed
            status = progress.status
            rounds += 1
            // A file of at most a few hundred KB: more rounds than that is a stall.
            guard rounds < 1000 else {
                Issue.record("\(entry.name) cut at \(cut): no end")
                return nil
            }
        }
        return true
    } catch {
        return nil
    }
}

@Suite struct RAR4DecoderEdgeTests {
    /// The first files of small sample archives (RAR 2.9, 2.0, 1.5), cut at every byte of their packed data: each cut throws or ends
    /// (a cut can still decode a file whose last bytes don't matter), never traps or stalls; the whole one decodes.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func cutAtEveryByte() throws {
        // LZ files at every byte; one tiny PPMd file (each cut restarts its model, slow in debug) every 37th byte.
        let lz = try Self.cutSweep(ppmd: false, files: 12, maximumSize: 8192, step: 1)
        let ppmd = try Self.cutSweep(ppmd: true, files: 1, maximumSize: 2048, step: 37)
        print("RAR4 cuts: \(lz.files) LZ files (versions \(lz.versions.sorted())), \(lz.cuts) cuts, \(lz.threw) threw; \(ppmd.files) PPMd file, \(ppmd.cuts) cuts")
        #expect(lz.files >= 3)
        #expect(lz.threw > 0)
    }

    /// The first compressed file of up to `files` small archives, LZ or (`ppmd`) RAR 2.9 PPMd, cut every `step` bytes.
    static func cutSweep(
        ppmd: Bool, files limit: Int, maximumSize: Int, step: Int
    ) throws -> (files: Int, cuts: Int, threw: Int, versions: Set<Int>) {
        let root = try #require(RAR4Survey.samples)
        var decoder = RAR4Decoder()
        var files = 0, cuts = 0, threw = 0
        var versions: Set<Int> = []
        for name in RAR4Survey.whole where files < limit {
            guard let bytes = try? Array(Data(contentsOf: root.appending(path: name))), bytes.count <= maximumSize,
                  let entries = RAR5TestEntry.rar4Entries(bytes),
                  let entry = entries.first(where: {
                      !$0.isDirectory && $0.method != 0 && !$0.isEncrypted && !$0.isSplit && !$0.solid
                          && [15, 20, 26, 29].contains($0.unpackVersion)
                  }),
                  entry.unpackVersion != 29 || files < 6 || ppmd else { continue }
            // A 2.9 file starting with a PPMd block: its first bit (unrar's `ReadTables30`).
            let first = entry.pieces[0].range.lowerBound
            guard ppmd == (entry.unpackVersion == 29 && bytes[first] & 0x80 != 0) else { continue }
            let packed = entry.pieces[0].range.count
            guard packed > 16, decodeCut(bytes, entry, cut: packed, decoder: &decoder) == true else { continue }
            files += 1
            versions.insert(entry.unpackVersion)
            for cut in stride(from: 0, to: packed, by: step) {
                cuts += 1
                if decodeCut(bytes, entry, cut: cut, decoder: &decoder) == nil { threw += 1 }
            }
        }
        return (files, cuts, threw, versions)
    }

    /// Solid streams where a file's tables are the previous file's: its end code says "new file, same tables"
    /// (`00`), so the next file reads none. Decoded in order each matches; restarted there without the previous
    /// file (a new stream), the same packed data doesn't. And files after "new file, new tables" (`01`) start with
    /// tables of their own.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func solidTablesFollowTheEndCode() throws {
        let root = try #require(RAR4Survey.samples)
        var keptTables = 0, newTables = 0, restartsFailed = 0
        for name in RAR4Survey.whole where keptTables < 8 {
            guard let bytes = try? Array(Data(contentsOf: root.appending(path: name))), bytes.count <= 1 << 20,
                  let entries = RAR5TestEntry.rar4Entries(bytes) else { continue }
            let files = entries.filter { !$0.isDirectory && $0.method != 0 }
            guard files.contains(where: \.solid),
                  files.allSatisfy({ !$0.isEncrypted && !$0.isSplit && $0.unpackVersion == 29 }) else { continue }
            var decoder = RAR4Decoder()
            for (index, entry) in files.enumerated() {
                let tablesKept = index > 0 && entry.solid && decoder.tablesRead
                let result = rar4Decode(bytes, [entry], chunk: 1 << 20, outputChunk: 1 << 20, decoder: &decoder)[0]
                // PPMd files (unsupported until that phase) end the archive's walk.
                if result.failure?.hasPrefix("unsupported") == true { break }
                #expect(result.failure == nil, "\(name) \(entry.name): \(result.failure!)")
                guard index > 0, entry.solid, result.failure == nil else { continue }
                if tablesKept {
                    keptTables += 1
                    // A new stream at the same packed data: no tables (a `00` end code doesn't send them).
                    var fresh = RAR4Decoder()
                    var alone = entry
                    alone.solid = false
                    let restarted = rar4Decode(bytes, [alone], chunk: 1 << 20, outputChunk: 1 << 20, decoder: &fresh)[0]
                    if restarted.failure != nil { restartsFailed += 1 }
                } else {
                    newTables += 1
                }
            }
        }
        print("RAR4 solid files: \(keptTables) with the previous tables, \(newTables) with their own")
        #expect(keptTables > 0)
        #expect(restartsFailed == keptTables)
    }
}

/// Decodes `entry` from its packed data cut to `cut` bytes, in pieces from `random` (or whole), output in 4 KiB pieces:
/// everything written (kept when it throws, as `OutputRawSpan` holds it) and whether it finished.
private func decodeCutOutput(
    _ bytes: [UInt8], _ entry: RAR5TestEntry, cut: Int, random: inout SplitMix64?, decoder: inout RAR4Decoder, solid: Bool = false
) -> (output: [UInt8], finished: Bool, error: BytesError?) {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16)
    defer { buffer.deallocate() }
    var output: [UInt8] = []
    do throws(BytesError) {
        try decoder.reset(
            for: RAR4Parameters(version: entry.unpackVersion, dictionarySize: entry.dictionarySize), solid: solid,
            decodedSize: entry.unpackedSize
        )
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
            guard rounds < 100_000 else { return (output, false, nil) }
        }
        return (output, true, nil)
    } catch {
        return (output, false, error)
    }
}

extension RAR4DecoderEdgeTests {
    /// Truncated streams decode the same whole and in random pieces: a reader past the data reads zeros, never what
    /// an earlier piece left in the staging area (the review's 28 chunk-dependent cases).
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func truncatedWholeAndInPieces() throws {
        // LZ files here; PPMd files (slow in debug: a model per cut) in the bulk suite.
        let (files, cuts) = try Self.truncatedSweep(ppmd: false)
        print("RAR4 truncated whole and in pieces: \(files) files, \(cuts) cuts")
        #expect(files > 0)
    }

    /// Up to 8 files of RAR 2.9 (LZ, or `ppmd`), 40 cuts each past the staging area's middle, whole and in pieces.
    static func truncatedSweep(ppmd: Bool) throws -> (files: Int, cuts: Int) {
        let root = try #require(RAR4Survey.samples)
        var decoder = RAR4Decoder()
        var files = 0, cuts = 0
        for name in RAR4Survey.whole where files < 8 {
            guard let bytes = try? Array(Data(contentsOf: root.appending(path: name))), bytes.count <= 1 << 20,
                  let entries = RAR5TestEntry.rar4Entries(bytes),
                  let entry = entries.first(where: {
                      !$0.isDirectory && $0.method != 0 && !$0.isEncrypted && !$0.isSplit && !$0.solid && $0.unpackVersion == 29
                  }),
                  ppmd == (bytes[entry.pieces[0].range.lowerBound] & 0x80 != 0) else { continue }
            let packed = entry.pieces[0].range.count
            // Larger than half the staging area, so pieces compact it.
            guard packed > 140_000 else { continue }
            files += 1
            var seed = SplitMix64(seed: UInt64(packed))
            for _ in 0..<40 {
                // Past the staging area's middle: where it compacts.
                let cut = 135_000 + Int(seed.next() % UInt64(packed - 135_000))
                var whole: SplitMix64? = nil
                var pieces: SplitMix64? = SplitMix64(seed: UInt64(cut))
                let a = decodeCutOutput(bytes, entry, cut: cut, random: &whole, decoder: &decoder)
                let b = decodeCutOutput(bytes, entry, cut: cut, random: &pieces, decoder: &decoder)
                cuts += 1
                #expect(a.output == b.output && a.finished == b.finished, "\(name) cut at \(cut): \(a.output.count) and \(b.output.count) bytes, finished \(a.finished) and \(b.finished), first difference at \(zip(a.output, b.output).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1)")
            }
        }
        return (files, cuts)
    }
}

extension RAR4DecoderEdgeTests {
    /// Every RAR 1.5 and 2.0/2.6 file (unpack versions 15, 20, 26: LZ and audio blocks) of the whole sample archives up to 4 MB
    /// decodes to its CRC-32, input whole and a byte at a time for the small ones.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func version15And20Samples() throws {
        let root = try #require(RAR4Survey.samples)
        var decoder = RAR4Decoder()
        var ok = 0, failed: [String] = []
        for name in RAR4Survey.whole {
            guard let bytes = try? Array(Data(contentsOf: root.appending(path: name))), bytes.count <= 4 << 20,
                  let entries = RAR5TestEntry.rar4Entries(bytes) else { continue }
            let files = entries.filter { !$0.isDirectory && $0.method != 0 }
            guard files.contains(where: { [15, 20, 26].contains($0.unpackVersion) }),
                  files.allSatisfy({ !$0.isEncrypted && !$0.isSplit && [15, 20, 26].contains($0.unpackVersion) }) else { continue }
            for chunk in bytes.count <= 8192 ? [1 << 20, 1] : [1 << 20] {
                for result in rar4Decode(bytes, files, chunk: chunk, outputChunk: chunk == 1 ? 7 : 1 << 20, decoder: &decoder) {
                    if let failure = result.failure { failed.append("\(name) \(result.name) (\(chunk)): \(failure)") } else { ok += 1 }
                }
            }
        }
        print("RAR4 1.5 and 2.0 samples: \(ok) ok, \(failed.count) failed")
        #expect(ok > 0)
        #expect(failed.isEmpty, "\(failed.prefix(10))")
    }
}

@Suite(.bulk) struct RAR4LegacyBulkTests {
    /// RAR 2.0's corpora (3.2 GB unpacked) and RAR's own installers (solid RAR 2.0 after an SFX stub: the archive
    /// starts at its marker block).
    @Test(arguments: [
        "zenodo-rar20/tmm030a1-tmm025a2.rar", "zenodo-rar20/TMM040C2.RP -TMM040C1.b2.rar", "rarlab-sfx/wrar290.exe",
        "rarlab-sfx/rar250.exe",
    ])
    func corpus(_ name: String) throws {
        let url = TestData.directory(set: "rar-corpora").appending(path: name)
        try #require(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)), "no \(name): Tools/test-data fetch")
        var bytes = try Array(Data(contentsOf: url, options: .alwaysMapped))
        let marker: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        let start = try #require((0...(bytes.count - marker.count)).first { bytes[$0..<($0 + marker.count)].elementsEqual(marker) })
        if start > 0 { bytes = Array(bytes[start...]) }
        let entries = try #require(RAR5TestEntry.rar4Entries(bytes))
        var decoder = RAR4Decoder()
        let results = rar4Decode(bytes, entries, chunk: 1 << 20, outputChunk: 4 << 20, decoder: &decoder)
        let failures = results.compactMap { result in result.failure.map { "\(result.name): \($0)" } }
        let versions = Dictionary(grouping: entries.filter { !$0.isDirectory && $0.method != 0 }, by: \.unpackVersion).mapValues(\.count)
        print(name, results.count, "files,", results.reduce(0) { $0 + $1.produced }, "bytes; versions:", versions)
        #expect(failures.isEmpty, "\(failures.prefix(10))")
    }
}

extension RAR4DecoderEdgeTests {
    /// junrar's RAR 1.5 and 2.0 samples (LZ, and audio blocks), cut at every byte of the first 256 (the first tables,
    /// cheap to decode), every 2,003rd after, and the last 16 (every 211th in the bulk suite): each cut throws or ends,
    /// never traps or stalls, and the same whole and in random pieces.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func legacyCuts() throws {
        let cuts = try Self.legacyCuts(
            [
                "BoatModernEnglish-regular-unpack15-dos.rar", "BoatModernEnglish-audio-text-unpack20.rar",
                "BoatModernEnglish-regular-unpack20.rar",
            ],
            step: 2003, head: 256
        )
        print("RAR4 1.5 and 2.0 cuts: \(cuts)")
    }

    /// Cuts of each file every `step` bytes, at each of the first `head`, and at the last 16, whole and in random
    /// pieces; the number of cuts.
    static func legacyCuts(_ names: [String], step: Int, head: Int = 0) throws -> Int {
        let root = try #require(RAR4Survey.samples)
        var decoder = RAR4Decoder()
        var cuts = 0
        for name in names {
            let bytes = try Array(Data(contentsOf: root.appending(path: "junrar/test/resources/com/github/junrar/audio/\(name)")))
            let entries = try #require(RAR5TestEntry.rar4Entries(bytes))
            let entry = try #require(entries.first { !$0.isDirectory && $0.method != 0 })
            let packed = entry.pieces[0].range.count
            let edges = Array(0..<min(head, packed)) + Array(max(0, packed - 16)...packed)
            for cut in Set(Array(stride(from: 0, to: packed, by: step)) + edges).sorted() {
                var whole: SplitMix64? = nil
                var pieces: SplitMix64? = SplitMix64(seed: UInt64(cut))
                let a = decodeCutOutput(bytes, entry, cut: cut, random: &whole, decoder: &decoder)
                let b = decodeCutOutput(bytes, entry, cut: cut, random: &pieces, decoder: &decoder)
                #expect(a.output == b.output && a.finished == b.finished, "\(name) cut at \(cut)")
                if cut == packed { #expect(a.finished, "\(name) whole: \(String(describing: a.error))") }
                cuts += 1
            }
        }
        return cuts
    }
}

extension RAR4LegacyBulkTests {
    /// RAR 2.9 PPMd files truncated past the staging area's middle, whole and in random pieces.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func ppmdTruncatedWholeAndInPieces() throws {
        let (files, cuts) = try RAR4DecoderEdgeTests.truncatedSweep(ppmd: true)
        print("RAR4 PPMd truncated whole and in pieces: \(files) files, \(cuts) cuts")
        #expect(files > 0)
    }

    /// Small archives' RAR 2.9 PPMd files cut at every byte (the fast form takes one, every 37th byte).
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func ppmdCutsEveryByte() throws {
        let sweep = try RAR4DecoderEdgeTests.cutSweep(ppmd: true, files: 6, maximumSize: 8192, step: 1)
        print("RAR4 PPMd cuts at every byte: \(sweep.files) files, \(sweep.cuts) cuts, \(sweep.threw) threw")
        #expect(sweep.files > 0)
    }

    /// The RAR 1.5 sample cut at every byte (43 K cuts), whole and in random pieces.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func legacyCutsEveryByte() throws {
        let cuts = try RAR4DecoderEdgeTests.legacyCuts(["BoatModernEnglish-regular-unpack15-dos.rar"], step: 1)
        print("RAR4 1.5 cuts at every byte: \(cuts)")
    }

    /// The fast form's files cut every 211 bytes and at the last 16.
    @Test(.enabled(if: RAR4Survey.samples != nil, "no RAR samples: Tools/test-data fetch rar-samples"))
    func legacyCutsEvery211() throws {
        let names = [
            "BoatModernEnglish-regular-unpack15-dos.rar", "BoatModernEnglish-audio-text-unpack20.rar",
            "BoatModernEnglish-regular-unpack20.rar",
        ]
        let cuts = try RAR4DecoderEdgeTests.legacyCuts(names, step: 211)
        print("RAR4 1.5 and 2.0 cuts every 211 bytes: \(cuts)")
    }
}

/// Bits written most significant first, as RAR 1.5–4.x reads them.
private struct BitStream {
    var bytes: [UInt8] = []
    var count = 0

    mutating func put(_ value: Int, _ width: Int) {
        for bit in stride(from: width - 1, through: 0, by: -1) {
            if count % 8 == 0 { bytes.append(0) }
            if value >> bit & 1 == 1 { bytes[bytes.count - 1] |= 0x80 >> (count % 8) }
            count += 1
        }
    }

    mutating func code(_ bits: String) {
        for bit in bits {
            put(bit == "1" ? 1 : 0, 1)
        }
    }

    /// A 2.0 table block's start: the flags (`keep`: lengths are deltas from the last tables) and the 19 level lengths.
    mutating func tables(keep: Bool = false, levels: [Int: Int]) {
        code(keep ? "01" : "00")
        for symbol in 0..<19 {
            put(levels[symbol] ?? 0, 4)
        }
    }
}

/// One RAR 2.0 file of a stream: all of `data`, `.finish`; the output and the error, if any.
private func decode20(_ data: [UInt8], size: Int, solid: Bool, decoder: inout RAR4Decoder) -> (output: [UInt8], error: BytesError?) {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 16, alignment: 16)
    defer { buffer.deallocate() }
    var output: [UInt8] = []
    do throws(BytesError) {
        try decoder.reset(for: RAR4Parameters(version: 20, dictionarySize: 1 << 20), solid: solid, decodedSize: size)
        var offset = 0
        var status = TransformStatus.needsInput
        while status != .finished {
            var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
            let progress: TransformProgress
            do throws(BytesError) {
                progress = try data.span.bytes.extracting(offset...).withUnsafeBytes { input throws(BytesError) in
                    try decoder.transform(RawSpan(_unsafeBytes: input), into: &span, flush: .finish)
                }
            } catch {
                output += buffer[..<span.finalize(for: buffer)]
                throw error
            }
            output += buffer[..<span.finalize(for: buffer)]
            offset += progress.consumed
            status = progress.status
        }
    } catch {
        return (output, error)
    }
    return (output, nil)
}

/// Solid RAR 2.0 streams after a file that failed, crafted bit by bit: the next file starts from the state unrar's
/// `Unpack20` leaves (`unpack20.cpp`).
@Suite struct RAR4LegacySolidAfterErrorTests {
    /// Tables whose lengths were read but not built (the data ended during them) are unrar's zeroed tables: symbol 0,
    /// 15 bits each, so the next file reads its data and runs out rather than writing its size without input.
    @Test func neverBuiltTablesTakeFifteenBits() {
        var decoder = RAR4Decoder()
        // All zeros: empty level lengths, so each of the 374 lengths takes 15 bits; they end at byte 711, past 710.
        let first = decode20([UInt8](repeating: 0, count: 710), size: 1, solid: false, decoder: &decoder)
        #expect(first.output.isEmpty && first.error == .insufficientData)
        // Symbols at bits 0, 15, …, while the byte is within the 100: 54 of them.
        let second = decode20([UInt8](repeating: 0, count: 100), size: 1000, solid: true, decoder: &decoder)
        #expect(second.output == [UInt8](repeating: 0, count: 54))
        #expect(second.error == .insufficientData)
    }

    /// A table read that fails mid-file still reads the last tables after it (unrar breaks to `ReadLastTables`): the
    /// next solid file decodes with those.
    @Test func failedTablesStillReadTheLastTables() {
        // Level codes: 0 → 00, 1 → 01, 16 → 10, 18 → 11 (a run of 11 + 7 bits' zeros).
        let levels = [0: 2, 1: 2, 16: 2, 18: 2]
        var bits = BitStream()
        // Main table: 0 → "0", 269 → "1".
        bits.tables(levels: levels)
        bits.code("01")
        bits.code("11"); bits.put(127, 7)
        bits.code("11"); bits.put(119, 7)
        bits.code("01")
        bits.code("11"); bits.put(93, 7)
        bits.code("000")
        // 269: new tables, which fail (a repeat at the first length).
        bits.code("1")
        bits.tables(levels: levels)
        bits.code("10"); bits.put(0, 2)
        // ReadLastTables: 269 with the first tables, then tables where 65 → "0", 269 → "1".
        bits.code("1")
        bits.tables(levels: levels)
        bits.code("11"); bits.put(54, 7)
        bits.code("01")
        bits.code("11"); bits.put(127, 7)
        bits.code("11"); bits.put(54, 7)
        bits.code("01")
        bits.code("11"); bits.put(93, 7)
        var decoder = RAR4Decoder()
        let first = decode20(bits.bytes + [UInt8](repeating: 0, count: 8), size: 10, solid: false, decoder: &decoder)
        #expect(first.output == [0, 0, 0] && first.error == nil)
        let second = decode20([UInt8](repeating: 0, count: 9), size: 4, solid: true, decoder: &decoder)
        #expect(second.output == Array("AAAA".utf8) && second.error == nil)
    }

    /// A table read starting past the data fails before reading its flags (unrar's opening `UnpReadBuf`): the last
    /// tables stay for the next file's delta lengths.
    @Test func tablesPastTheDataChangeNothing() {
        // Level codes: 8 → 00, 9 → 01, 18 → 10.
        var bits = BitStream()
        // Main table: 269 → "00000000", 65 → "000000010".
        bits.tables(levels: [8: 2, 9: 2, 18: 2])
        bits.code("10"); bits.put(54, 7)
        bits.code("01")
        bits.code("10"); bits.put(127, 7)
        bits.code("10"); bits.put(54, 7)
        bits.code("00")
        bits.code("10"); bits.put(93, 7)
        bits.code("000000010000000010")
        // 17 bytes exactly: the third symbol is 269 from past the data, its tables start a byte past it.
        #expect(bits.count == 136)
        var decoder = RAR4Decoder()
        let first = decode20(bits.bytes, size: 3, solid: false, decoder: &decoder)
        #expect(first.output == Array("AA".utf8) && first.error == .insufficientData)
        // 269, then tables of deltas 0 from the last (level 0 → "0"), then 65 twice.
        var next = BitStream()
        next.code("00000000")
        next.tables(keep: true, levels: [0: 1])
        next.code(String(repeating: "0", count: 374))
        next.code("000000010000000010")
        let second = decode20(next.bytes + [UInt8](repeating: 0, count: 8), size: 2, solid: true, decoder: &decoder)
        #expect(second.output == Array("AA".utf8) && second.error == nil)
    }
}
