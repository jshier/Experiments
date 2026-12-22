import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Testing

/// compress(1)'s LZW (`.Z`) against `compress` (macOS's, BSD's `zopen`) and `gzip -d`: every code width compress
/// writes, block mode's clears, the groups of eight codes cut short at each width change and clear, KwKwK codes, and
/// streams that arrive a byte at a time. (macOS's `uncompress` and `gzip -d` refuse widths under 12, which its
/// `compress -b 9…11` still writes: those are checked against the input.)
@Suite struct LZWDecoderTests {
    static let sizes = [1, 2, 3, 255, 256, 257, 4_095, 4_096, 65_535, 65_536, 65_537, 300_001]

    /// The widths the installed `compress` writes: ncompress (Linux) writes streams at 9 that neither it nor `gzip -d`
    /// reads back (`referenceEncoderStreams` has 9 everywhere).
    #if os(Linux)
    static let compressWidths = 10...16
    #else
    static let compressWidths = 9...16
    #endif

    /// `compress -b bits` of text, random, and mixed inputs, decoded every way, at every width.
    @Test(arguments: compressWidths)
    func roundTripsAtEveryWidth(_ bits: Int) throws {
        for (name, data) in [
            ("text", SampleBytes.text(200_001, seed: 1)), ("random", SampleBytes.random(70_001, seed: 2)),
            ("mixed", StreamedSamples.mixed(150_003, seed: 3)), ("zeros", StreamedSamples.zeros(100_000)),
        ] {
            let stream = try ReferenceTools.compressLZW(data, bits: bits)
            try StreamedDecoding.checkAll(stream, .lzw, expected: data, "-b \(bits) \(name)")
        }
    }

    /// Sizes around the codes' and the table's edges, at the default width.
    @Test func roundTripsAtEdgeSizes() throws {
        for size in Self.sizes {
            let data = SampleBytes.mixed(size, seed: UInt64(size))
            let stream = try ReferenceTools.compressLZW(data)
            #expect(try StreamedDecoding.staged(stream, .lzw) == data, "\(size)")
            #expect(try StreamedDecoding.whole(stream, .lzw, capacity: size) == data, "\(size)")
        }
    }

    /// `gzip -d` (also BSD's `zopen`, macOS's) agrees on 12-bit and 16-bit streams.
    @Test(.enabled(if: ReferenceTools.gzip != nil, "gzip isn't installed"), arguments: [12, 16])
    func gzipAgrees(_ bits: Int) throws {
        let data = StreamedSamples.mixed(400_003, seed: 4)
        let stream = try ReferenceTools.compressLZW(data, bits: bits)
        let reference = try ExternalTool.output(#require(ReferenceTools.gzip), ["-d", "-c"], input: stream)
        #expect(reference == data)
        #expect(try StreamedDecoding.staged(stream, .lzw) == reference)
    }

    /// Streams `compress` can't be asked for, from the reference encoder below: block mode off (code 256 an entry), and
    /// a clear every time the table fills (compress clears only when its ratio drops), at every width; both with KwKwK
    /// codes (runs make them).
    @Test(arguments: 9...16)
    func referenceEncoderStreams(_ bits: Int) throws {
        // The run first, so its KwKwK codes come before a table without clears fills.
        let data = StreamedSamples.zeros(5_000) + SampleBytes.text(60_000, seed: 5) + SampleBytes.random(30_000, seed: 6)
            + SampleBytes.mixed(40_000, seed: 7)
        for blockMode in [false, true] {
            let stream = LZWTestEncoder.encode(data, maximumBits: bits, blockMode: blockMode)
            #expect(LZWTestEncoder.kwkwkCount(data, maximumBits: bits, blockMode: blockMode) > 0)
            try StreamedDecoding.checkAll(stream, .lzw, expected: data, "-b \(bits) block mode \(blockMode)")
        }
    }

    /// The encoder below writes compress's bytes, so its streams test what compress's would.
    @Test(arguments: [12, 16])
    func referenceEncoderMatchesCompress(_ bits: Int) throws {
        let data = SampleBytes.text(100_000, seed: 8)
        // The two agree byte for byte until the table is full (then compress clears when its ratio drops, this encoder
        // never): all of a 16-bit stream this short. A 12-bit one fills, so it's only decoded.
        let ours = LZWTestEncoder.encode(data, maximumBits: bits, blockMode: true, clearsWhenFull: false)
        let theirs = try ReferenceTools.compressLZW(data, bits: bits)
        if bits == 16 {
            #expect(ours == theirs)
        } else {
            #expect(try StreamedDecoding.staged(ours, .lzw) == data)
        }
    }

    /// A byte at a time through the staged input: no quadratic rescans.
    @Test(.timeLimit(.minutes(1))) func tricklesAByteAtATime() throws {
        let data = SampleBytes.text(150_000, seed: 9)
        let stream = try ReferenceTools.compressLZW(data, bits: 13)
        #expect(try StreamedDecoding.staged(stream, .lzw, step: 1) == data)
        #expect(try StreamedDecoding.transformed(stream, .lzw, step: 1, room: 4_096) == data)
    }

    /// Output a byte at a time: every string split over calls (the side buffer).
    @Test func outputAByteAtATime() throws {
        let data = StreamedSamples.zeros(20_000) + SampleBytes.text(20_000, seed: 10)
        let stream = try ReferenceTools.compressLZW(data)
        #expect(try StreamedDecoding.transformed(stream, .lzw, step: 1_000, room: 1) == data)
    }

    /// Every cut of a small stream decodes to a prefix of the data (the format has no end, so a cut is a shorter
    /// stream), or, before the first code, asks for more.
    @Test func everyCutIsAPrefix() throws {
        let data = SampleBytes.mixed(3_000, seed: 11)
        let stream = try ReferenceTools.compressLZW(data, bits: 10)
        for cut in 0...stream.count {
            let piece = Array(stream.prefix(cut))
            if cut < 5 {
                // The header and a 9-bit first code take 5 bytes.
                #expect(throws: BytesError.insufficientData) { _ = try StreamedDecoding.staged(piece, .lzw) }
                continue
            }
            let output = try StreamedDecoding.staged(piece, .lzw)
            #expect(data.starts(with: output), "cut \(cut)")
        }
    }

    @Test func headerErrors() throws {
        // Not compress's magic.
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged([0x1F, 0x9E, 0x90, 0x41, 0x00], .lzw) }
        // Widths compress never writes.
        #expect(throws: BytesError.unsupported) { _ = try StreamedDecoding.staged([0x1F, 0x9D, 0x91, 0x41, 0x00], .lzw) }
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged([0x1F, 0x9D, 0x88, 0x41, 0x00], .lzw) }
        // A header alone, or with less than a code: as `uncompress` and `gzip -d`, too short.
        #expect(throws: BytesError.insufficientData) { _ = try StreamedDecoding.staged([0x1F, 0x9D, 0x90], .lzw) }
        #expect(throws: BytesError.insufficientData) { _ = try StreamedDecoding.whole([0x1F, 0x9D, 0x90, 0x41], .lzw, capacity: 10) }
        // The unused flag bits are ignored, as both tools do.
        #expect(try StreamedDecoding.staged([0x1F, 0x9D, 0xF0, 0x41, 0x00], .lzw) == [0x41])
    }

    /// Codes the table doesn't hold yet are refused: a first code past the bytes, and a code past the next entry.
    @Test func codeErrors() throws {
        // First code 0x141 (321).
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged([0x1F, 0x9D, 0x90, 0x41, 0x01], .lzw) }
        // 'A' (0x41), then 300 while the next entry is 257.
        let codes = LZWTestEncoder.pack([0x41, 300], width: 9)
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged([0x1F, 0x9D, 0x90] + codes, .lzw) }
        // 'A', then 257 (KwKwK: "AA"), then 258 ("AAA", KwKwK again).
        let kwkwk = LZWTestEncoder.pack([0x41, 257, 258], width: 9)
        #expect(try StreamedDecoding.staged([0x1F, 0x9D, 0x90] + kwkwk, .lzw) == Array(repeating: 0x41, count: 6))
        // A clear as the first code.
        let clear = LZWTestEncoder.pack([256], width: 9)
        #expect(throws: BytesError.invalidValue) { _ = try StreamedDecoding.staged([0x1F, 0x9D, 0x90] + clear, .lzw) }
    }

    /// The group padding is skipped exactly: a stream whose padding (after a clear) is junk rather than zeros still
    /// decodes, and one whose padding was dropped doesn't decode to the data.
    @Test func groupPaddingIsSkipped() throws {
        let data = SampleBytes.text(30_000, seed: 12)
        var stream = LZWTestEncoder.encode(data, maximumBits: 9, blockMode: true, padding: 0xA5)
        #expect(try StreamedDecoding.staged(stream, .lzw) == data)
        stream = LZWTestEncoder.encode(data, maximumBits: 9, blockMode: true, padsGroups: false)
        #expect((try? StreamedDecoding.staged(stream, .lzw)) != data)
    }
}

/// Large inputs and every cut.
@Suite(.bulk) struct LZWDecoderBulkTests {
    /// Several megabytes at every width, from `compress` (16-bit streams also through `gzip -d`).
    @Test(arguments: 9...16)
    func largeStreams(_ bits: Int) throws {
        let data = StreamedSamples.mixed(6_000_007, seed: UInt64(bits))
        let stream = try ReferenceTools.compressLZW(data, bits: bits)
        try StreamedDecoding.checkAll(stream, .lzw, expected: data, "-b \(bits)")
        #expect(try StreamedDecoding.staged(stream, .lzw, step: 999) == data)
    }

    /// Every size from 1 to 600 bytes of text and random bytes.
    @Test func everySmallSize() throws {
        for size in 1...600 {
            for data in [SampleBytes.text(size, seed: UInt64(size)), SampleBytes.random(size, seed: UInt64(size))] {
                let stream = try ReferenceTools.compressLZW(data, bits: 12)
                #expect(try StreamedDecoding.staged(stream, .lzw) == data, "\(size)")
            }
        }
    }

    /// Every cut of a stream with clears at every width (the reference encoder's), each a prefix of the data.
    @Test func everyCutWithClears() throws {
        let data = SampleBytes.mixed(12_000, seed: 13)
        let stream = LZWTestEncoder.encode(data, maximumBits: 9, blockMode: true)
        for cut in 5...stream.count {
            let output = try StreamedDecoding.staged(Array(stream.prefix(cut)), .lzw)
            guard data.starts(with: output) else {
                Issue.record("cut \(cut) of \(stream.count)")
                return
            }
        }
    }
}

/// compress's encoder, as BSD's `zopen` writes (macOS's `compress`): codes in groups of eight at the current width, the
/// whole group buffer written when the width changes or a clear is sent. For streams `compress` can't be asked for.
enum LZWTestEncoder {
    /// Encodes `data` with codes of up to `maximumBits` bits.
    ///
    /// - Parameters:
    ///   - clearsWhenFull: In block mode, send a clear whenever the table fills (compress waits for its ratio to drop).
    ///   - padding: A byte to make group padding of (`nil`: compress's, whatever its buffer held from earlier groups).
    ///   - padsGroups: Pad a cut-short group to its whole length, as compress does (`false` makes a broken stream).
    static func encode(
        _ data: [UInt8], maximumBits: Int, blockMode: Bool, clearsWhenFull: Bool = true, padding: UInt8? = nil, padsGroups: Bool = true
    ) -> [UInt8] {
        var writer = Writer(maximumBits: maximumBits, padding: padding, padsGroups: padsGroups)
        var output: [UInt8] = [0x1F, 0x9D, UInt8(maximumBits) | (blockMode ? 0x80 : 0)]
        guard let first = data.first else { return [] }
        var table: [Int: Int] = [:]
        let tableLimit = 1 << maximumBits
        var next = blockMode ? 257 : 256
        var entry = Int(first)
        for byte in data.dropFirst() {
            let key = Int(byte) << 20 | entry
            if let code = table[key] {
                entry = code
                continue
            }
            writer.output(entry, next: next, into: &output)
            entry = Int(byte)
            if next < tableLimit {
                table[key] = next
                next += 1
            } else if blockMode, clearsWhenFull {
                table.removeAll(keepingCapacity: true)
                next = 257
                writer.clear(into: &output)
            }
        }
        writer.output(entry, next: next, into: &output)
        writer.finish(into: &output)
        return output
    }

    /// How many codes `encode` writes for strings defined by the code before (KwKwK).
    static func kwkwkCount(_ data: [UInt8], maximumBits: Int, blockMode: Bool) -> Int {
        // Replays the decoder's table: a code equal to the next entry is KwKwK.
        var table: [Int: Int] = [:]
        let tableLimit = 1 << maximumBits
        var next = blockMode ? 257 : 256
        var entry = Int(data[0])
        var count = 0
        var lastDefined = -1
        for byte in data.dropFirst() {
            let key = Int(byte) << 20 | entry
            if let code = table[key] {
                entry = code
                continue
            }
            if entry == lastDefined { count += 1 }
            entry = Int(byte)
            if next < tableLimit {
                table[key] = next
                lastDefined = next
                next += 1
            } else if blockMode {
                table.removeAll(keepingCapacity: true)
                next = 257
                lastDefined = -1
            }
        }
        return count
    }

    /// Codes packed low bit first at one width (no groups): for hand-made streams.
    static func pack(_ codes: [Int], width: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        var bits = 0, count = 0
        for code in codes {
            bits |= code << count
            count += width
            while count >= 8 {
                bytes.append(UInt8(truncatingIfNeeded: bits))
                bits >>= 8
                count -= 8
            }
        }
        if count > 0 { bytes.append(UInt8(truncatingIfNeeded: bits)) }
        return bytes
    }

    /// `zopen`'s `output()`: a group buffer of `width` bytes, never cleared (a cut-short group's padding is whatever an
    /// earlier group left there), each code's last byte written whole.
    struct Writer {
        let maximumBits: Int
        /// A byte to fill each new group with, instead of `zopen`'s stale bytes.
        let padding: UInt8?
        let padsGroups: Bool
        var width = 9
        var maximumCode = 511
        var group: [UInt8]
        var offset = 0
        var clearing = false

        init(maximumBits: Int, padding: UInt8?, padsGroups: Bool) {
            self.maximumBits = maximumBits
            self.padding = padding
            self.padsGroups = padsGroups
            group = [UInt8](repeating: padding ?? 0, count: 16)
        }

        mutating func output(_ code: Int, next: Int, into output: inout [UInt8]) {
            // `zopen`: the first byte keeps its bits below the code; the middle and last bytes are the code's alone.
            var index = offset >> 3
            let shift = offset & 7
            var bits = width
            var rest = code
            group[index] = group[index] & UInt8((1 << shift) - 1) | UInt8(truncatingIfNeeded: rest << shift)
            index += 1
            bits -= 8 - shift
            rest >>= 8 - shift
            if bits >= 8 {
                group[index] = UInt8(truncatingIfNeeded: rest)
                index += 1
                rest >>= 8
                bits -= 8
            }
            if bits > 0 { group[index] = UInt8(truncatingIfNeeded: rest) }
            offset += width
            if offset == width * 8 {
                output += group.prefix(width)
                resetGroup()
            }
            if next > maximumCode || clearing {
                if offset > 0 {
                    output += padsGroups ? group.prefix(width) : group.prefix((offset + 7) / 8)
                    resetGroup()
                }
                if clearing {
                    width = 9
                    maximumCode = 511
                    clearing = false
                } else {
                    width += 1
                    maximumCode = width == maximumBits ? 1 << maximumBits : (1 << width) - 1
                }
            }
        }

        mutating func clear(into output: inout [UInt8]) {
            clearing = true
            self.output(256, next: 257, into: &output)
        }

        mutating func finish(into output: inout [UInt8]) {
            if offset > 0 { output += group.prefix((offset + 7) / 8) }
        }

        private mutating func resetGroup() {
            offset = 0
            guard let padding else { return }
            for index in group.indices {
                group[index] = padding
            }
        }
    }
}
