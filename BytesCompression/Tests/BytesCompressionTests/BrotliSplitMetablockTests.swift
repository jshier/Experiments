import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import CBrotli
import Foundation
import Testing

/// Qualities 3 to 9: their match finders and the static dictionary, and (4 and up) meta-blocks with block types and
/// literal contexts. Every stream is decoded by Google's decoder, Apple's, and ours.
@Suite struct BrotliSplitMetablockTests {
    static let qualities = Array(3...9)

    /// `input` through a new encoder's one call, decoded by all three.
    @discardableResult
    static func check(
        _ input: [UInt8], quality: Int, windowBits: Int = 22, _ name: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation
    ) -> [UInt8] {
        let encoded = brotliEncodeAll(input, quality: quality, windowBits: windowBits)
        checkDecodes(encoded, to: input, "\(name()), quality \(quality), window \(windowBits)", sourceLocation: sourceLocation)
        return encoded
    }

    static func checkDecodes(_ encoded: [UInt8], to input: [UInt8], _ name: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(googleBrotliDecompress(encoded) == .decoded(input), "Google: \(name())", sourceLocation: sourceLocation)
        #expect(brotliDecodeAll(encoded) == .decoded(input), "Bytes: \(name())", sourceLocation: sourceLocation)
        #expect(AppleCompression.decode(encoded, capacity: input.count + 64, .brotli) == input, "Apple: \(name())", sourceLocation: sourceLocation)
    }

    // MARK: Inputs

    /// Pages of markup, which has the static dictionary's words, whole and cut short.
    static let markup = Array(
        """
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Information about development</title>
        <link rel="stylesheet" type="text/css" href="/style.css"><script type="text/javascript" src="/main.js"></script></head>
        <body><div class="content"><h1>International conference</h1><p>The government announced, according to the department, \
        that additional information would be available throughout the following years.</p></div></body></html>

        """.utf8
    )

    /// Stretches whose literals, commands, and distances all change their statistics: text, records, digits, and noise in turn.
    static func patchwork(_ count: Int, seed: UInt64) -> [UInt8] {
        var rng = SplitMix64(seed: seed)
        var bytes: [UInt8] = []
        var kind = 0
        while bytes.count < count {
            let length = Int.random(in: 3_000...40_000, using: &rng)
            switch kind % 5 {
            case 0: bytes += SampleBytes.text(length, seed: rng.next())
            case 1:
                let alphabet = UInt8.random(in: 2...64, using: &rng)
                bytes += (0..<length).map { _ in UInt8(truncatingIfNeeded: rng.next()) % alphabet &+ 128 }
            case 2: bytes += SampleBytes.periodic(length, period: Int.random(in: 1...300, using: &rng), seed: rng.next())
            case 3: bytes += (0..<(length / 8)).flatMap { index in Array("\(index * 7 % 1000),\(UInt16(truncatingIfNeeded: rng.next()));".utf8) }
            default: bytes += SampleBytes.random(length / 4, seed: rng.next())
            }
            kind += Int.random(in: 1...4, using: &rng)
        }
        return Array(bytes.prefix(count))
    }

    /// Short copies, runs, and literals in any mixture: every kind of command.
    static func jumble(_ count: Int, _ rng: inout SplitMix64) -> [UInt8] {
        var bytes: [UInt8] = []
        let alphabet = UInt8.random(in: 1...255, using: &rng)
        while bytes.count < count {
            switch Int.random(in: 0..<5, using: &rng) {
            case 0, 1:
                for _ in 0..<Int.random(in: 1...20, using: &rng) {
                    bytes.append(UInt8(truncatingIfNeeded: rng.next()) % alphabet)
                }
            case 2 where !bytes.isEmpty:
                let distance = Int.random(in: 1...bytes.count, using: &rng)
                for _ in 0..<Int.random(in: 2...40, using: &rng) {
                    bytes.append(bytes[bytes.count - distance])
                }
            case 3: bytes += [UInt8](repeating: UInt8(truncatingIfNeeded: rng.next()), count: Int.random(in: 1...300, using: &rng))
            default:
                let start = Int.random(in: 0..<(markup.count - 30), using: &rng)
                bytes += markup[start..<(start + Int.random(in: 4...30, using: &rng))]
            }
        }
        return Array(bytes.prefix(count))
    }

    // MARK: Small and odd inputs

    /// Every length from nothing to past the 8-byte words the finders load, of four kinds.
    @Test(arguments: qualities)
    func everySmallLength(quality: Int) {
        for length in 0...40 {
            Self.check(Array(Self.markup.prefix(length)), quality: quality, "markup \(length)")
            Self.check([UInt8](repeating: 0x61, count: length), quality: quality, "one byte \(length)")
            Self.check((0..<length).map { UInt8($0 * 7 & 0xFF) }, quality: quality, "all different \(length)")
            Self.check((0..<length).map { UInt8($0 % 3) }, quality: quality, "period 3 \(length)")
        }
    }

    /// Commands of every kind, in every window: distances past the window are never used, the dictionary's start where it ends.
    @Test(arguments: qualities)
    func jumblesInEveryWindow(quality: Int) {
        var rng = SplitMix64(seed: 0x5EED + UInt64(quality))
        for round in 0..<90 {
            let input = Self.jumble(Int.random(in: 1...6_000, using: &rng), &rng)
            Self.check(input, quality: quality, windowBits: 10 + round % 15, "round \(round)")
        }
    }

    /// The static dictionary's words: at the data's start, cut at each length by its end, and after a window's worth of data.
    @Test(arguments: [4, 5, 7, 9])
    func dictionaryWords(quality: Int) {
        let page = Self.check(Self.markup, quality: quality, "markup")
        #expect(page.count < brotliEncodeAll(Self.markup, quality: 3).count * 9 / 10, "words were found (quality 3 doesn't look for them)")
        for length in (Self.markup.count - 60)..<Self.markup.count {
            Self.check(Array(Self.markup.prefix(length)), quality: quality, "cut at \(length)")
        }
        var rng = SplitMix64(seed: 0xD1C7)
        for windowBits in [10, 11, 16] {
            let before = (0..<(3 << windowBits)).map { _ in UInt8(truncatingIfNeeded: rng.next()) | 0x80 }
            Self.check(before + Self.markup + before + Self.markup, quality: quality, windowBits: windowBits, "after \(before.count) bytes")
        }
    }

    // MARK: Blocks and contexts

    /// Data whose statistics change: several types in each category, returned to and not.
    @Test(arguments: qualities)
    func changingStatistics(quality: Int) {
        for seed in 0..<3 as Range<UInt64> {
            let input = Self.patchwork(700_000, seed: seed)
            Self.check(input, quality: quality, "patchwork \(seed)")
        }
    }

    /// Text with characters of two and three bytes: literals in every static context.
    @Test(arguments: [4, 5, 7, 9])
    func contexts(quality: Int) {
        var rng = SplitMix64(seed: 0xC0)
        let words = ["naïve", "Straße", "日本語", "Ελλάδα", "plain", "(1,234)", "\"quoted\"", "A.B.", "<b>", "привет", "50%", "x:y;"]
        let input = Array((0..<60_000).map { _ in words[Int.random(in: 0..<words.count, using: &rng)] + String(rng.next() % 97) }.joined(separator: " ").utf8)
        let encoded = Self.check(input, quality: quality, "UTF-8")
        #expect(encoded.count < googleBrotliCompress(input, quality: Int32(quality)).count * 51 / 50)
    }

    /// Literals without copies worth making, whose alphabet changes every 20,000: literal types alone, more than there may be. Sampled all at
    /// once they look like noise (and were stored).
    @Test(arguments: [4, 5, 7, 9])
    func moreLiteralTypesThanThereAre(quality: Int) {
        var rng = SplitMix64(seed: 0x77)
        let input = (0..<40).flatMap { block in
            (0..<20_000).map { _ in UInt8(truncatingIfNeeded: rng.next() % 23) &* 3 &+ UInt8(truncatingIfNeeded: block * 11) }
        }
        let encoded = Self.check(input, quality: quality, "40 alphabets")
        // 23 equally likely symbols take 4.53 bits; in one code for all, nearly 8.
        #expect(encoded.count < input.count * 8 / 10)
    }

    /// Sizes around the meta-block's (512 KB) and the smallest blocks', and stretches that are stored between others.
    @Test(arguments: [4, 5, 7, 9])
    func metablockEdges(quality: Int) {
        let data = Self.patchwork(1_100_000, seed: 9)
        for count in [511, 512, 1023, 1024, 1025, 4095, 4096, 4097, (1 << 19) - 1, 1 << 19, (1 << 19) + 1] {
            Self.check(Array(data.prefix(count)), quality: quality, "\(count) bytes")
        }
        let noise = SampleBytes.random(1 << 19, seed: 4)
        Self.check(noise + data.prefix(70_000) + noise + data.prefix(70_000), quality: quality, "stored meta-blocks between")
    }

    /// More commands than a meta-block holds: records of a new byte and two old ones, each a command of its own at quality 5.
    @Test func moreCommandsThanAMetablockHolds() {
        var rng = SplitMix64(seed: 0xC3)
        let input = (0..<200_000).flatMap { _ -> [UInt8] in [UInt8(truncatingIfNeeded: rng.next()), 0x2C, 0x0A] }
        let encoded = Self.check(input, quality: 5, "3-byte records")
        #expect(encoded.count <= googleBrotliCompress(input, quality: 5).count * 101 / 100)
    }

    /// A copy that starts in a meta-block and runs far past its end: longer than the room there is for a meta-block stored.
    @Test(arguments: qualities)
    func longLastCopies(quality: Int) {
        let noise = SampleBytes.random(300_000, seed: 21)
        for copied in [20_000, 24_000, 30_000, 299_000] {
            let tail = SampleBytes.random((1 << 19) - 300_000 - 1_000, seed: 22)
            Self.check(noise + tail + noise.prefix(copied) + [1, 2, 3], quality: quality, "\(copied) of noise copied")
        }
        Self.check(noise + [UInt8](repeating: 0, count: 3_000_000) + noise, quality: quality, "3 MB of zeros")
    }

    // MARK: Reuse, streams, lanes

    /// A used encoder writes a fresh one's bytes, whatever it encoded before (the table's slots and entries depend on positions).
    @Test(arguments: [3, 4, 5, 6, 9])
    func reusedEncodersWriteTheSame(quality: Int) throws {
        var encoder = BrotliEncoder(quality: quality)
        var rng = SplitMix64(seed: 0x0E)
        var output = [UInt8](repeating: 0, count: 2_000_000)
        for round in 0..<24 {
            let count = round % 8 == 7 ? 1_200_000 : Int.random(in: 0...20_000, using: &rng)
            let input = round % 8 == 7 ? Self.patchwork(count, seed: 31) : Self.jumble(count, &rng)
            let produced = try output.withOutputRawSpan { span throws(BytesError) in
                try encoder.compressAll(input.span.bytes, into: &span)
                return span.byteCount
            }
            #expect(Array(output[..<produced]) == brotliEncodeAll(input, quality: quality), "round \(round), \(count) bytes")
        }
    }

    /// A few bytes at a time, each flushed: positions near each piece's end are hashed once the data goes on, and contexts
    /// reach into the pieces before.
    @Test(arguments: [3, 4, 5, 6, 9])
    func flushedPieces(quality: Int) throws {
        let input = Self.markup + Self.patchwork(6_000, seed: 2) + Self.markup
        for chunk in [1, 2, 3, 7, 8, 9, 64, 1000] {
            let part = chunk < 7 ? Array(input.prefix(1_200)) : input
            for windowBits in [10, 18] {
                let encoded = try brotliEncodeStreaming(part, quality: quality, windowBits: windowBits, chunk: chunk, outputChunk: 1 << 16, flush: .flush)
                Self.checkDecodes(encoded, to: part, "chunks of \(chunk), window \(windowBits), quality \(quality)")
            }
        }
        // Flushed pieces find what came before them.
        let pages = Array(repeating: Self.markup, count: 20).flatMap(\.self)
        let encoded = try brotliEncodeStreaming(pages, quality: quality, chunk: Self.markup.count, outputChunk: 1 << 16, flush: .flush)
        #expect(encoded.count < brotliEncodeAll(Self.markup, quality: quality).count + 20 * 12)
    }

    /// A window that slides: the buffer's start moves, positions don't.
    @Test(arguments: [3, 4, 5, 6, 9])
    func slidingWindows(quality: Int) throws {
        let input = Self.patchwork(1_500_000, seed: 77)
        for windowBits in [10, 16] {
            let encoded = try brotliEncodeStreaming(input, quality: quality, windowBits: windowBits, chunk: 50_000, outputChunk: 1 << 16)
            Self.checkDecodes(encoded, to: input, "window \(windowBits), quality \(quality)")
        }
    }

    /// Chunks on lanes: history before each, last distances unknown, contexts from the bytes before it.
    @Test(arguments: [3, 4, 5, 6, 9])
    func lanes(quality: Int) throws {
        let input = Self.patchwork(1_400_000, seed: 5)
        for (chunkSize, historySize) in [(32 << 10, 0), (64 << 10, 32 << 10), (512 << 10, 256 << 10)] {
            var encoder = ParallelBrotliEncoder(quality: quality, chunkSize: chunkSize, historySize: historySize, lanes: 3)
            var output = [UInt8](repeating: 0, count: encoder.maximumCompressedSize(forByteCount: input.count))
            let produced = try output.withOutputRawSpan { span throws(BytesError) in
                try encoder.compressAll(input.span.bytes, into: &span)
                return span.byteCount
            }
            Self.checkDecodes(Array(output[..<produced]), to: input, "chunks of \(chunkSize), history \(historySize), quality \(quality)")
        }
    }

    /// No room: an error, and the encoder goes on with the next stream.
    @Test(arguments: qualities)
    func outputRoom(quality: Int) throws {
        let input = Self.patchwork(600_000, seed: 3)
        let whole = brotliEncodeAll(input, quality: quality)
        var encoder = BrotliEncoder(quality: quality)
        var output = [UInt8](repeating: 0, count: whole.count)
        for room in [0, 1, 100, whole.count / 2, whole.count - 1] {
            var short = [UInt8](repeating: 0, count: room)
            #expect(throws: BytesError.insufficientCapacity) {
                try short.withOutputRawSpan { span throws(BytesError) in
                    try encoder.compressAll(input.span.bytes, into: &span)
                }
            }
        }
        let produced = try output.withOutputRawSpan { span throws(BytesError) in
            try encoder.compressAll(input.span.bytes, into: &span)
            return span.byteCount
        }
        #expect(Array(output[..<produced]) == whole)
    }

    /// A stream in small flushed pieces outgrows its table, twice: the history goes into the larger one, so a page sent again is found after each, and a used
    /// encoder, whose table is large already, writes the same.
    @Test(arguments: [3, 4, 5, 6, 9])
    func tablesThatGrow(quality: Int) throws {
        func stream(_ input: [UInt8], _ encoder: inout BrotliEncoder) throws -> [UInt8] {
            var output = [UInt8](repeating: 0, count: input.count + (1 << 16))
            var offset = 0
            let count = try output.withOutputRawSpan { span throws(BytesError) in
                while offset < input.count {
                    // 1 KB at a time while the table is small, then 64 KB.
                    let end = min(offset + (offset < 90_000 ? 1_000 : 65_536), input.count)
                    let progress = try encoder.compress(input.span.bytes.extracting(offset..<end), into: &span, flush: end == input.count ? .finish : .flush)
                    offset += progress.consumed
                }
                return span.byteCount
            }
            return Array(output[..<count])
        }
        // What's repeated across each growth (from 64 KB on, quality 4's last at 1 MB) is noise, so only the table can find it.
        let noise = SampleBytes.random(30_000, seed: 40)
        let input = noise + Self.patchwork(34_000, seed: 41) + noise + Self.patchwork(950_000, seed: 42) + noise + Self.patchwork(20_000, seed: 43) + noise
        var encoder = BrotliEncoder(quality: quality)
        let fresh = try stream(input, &encoder)
        Self.checkDecodes(fresh, to: input, "grown, quality \(quality)")
        let parts = [Self.patchwork(34_000, seed: 41), Self.patchwork(950_000, seed: 42), Self.patchwork(20_000, seed: 43)]
        var apart = 0
        for part in parts {
            encoder.reset()
            apart += try stream(part, &encoder).count
        }
        #expect(fresh.count < apart + noise.count + 8_000, "the noise was found again: \(fresh.count), its parts \(apart)")
        encoder.reset()
        #expect(try stream(input, &encoder) == fresh, "a used encoder")
    }

    /// `maximumCompressedSize` is always enough room, for inputs whose codes' descriptions are as long as their savings allow: every insert length's code, skewed
    /// literals, and copies that hardly pay for themselves (4 bytes from 16 KB back) between ones that do.
    @Test(arguments: 1...9)
    func theBoundIsEnough(quality: Int) throws {
        var encoder = BrotliEncoder(quality: quality)
        var fragmentless = BrotliEncoder(quality: quality)
        fragmentless.allowsFragments = false
        for seed in 0..<2 as Range<UInt64> {
            let input = Self.costlyCodes(30_000, seed: seed)
            // As it grows, what it saves passes what its codes' descriptions take somewhere.
            for length in Array(stride(from: 1, to: 700, by: 37)) + Array(stride(from: 16_600, to: input.count, by: 701)) {
                var output = [UInt8](repeating: 0, count: BrotliEncoder.maximumCompressedSize(forByteCount: length))
                let piece = Array(input.suffix(length))
                try output.withOutputRawSpan { span throws(BytesError) in try encoder.compressAll(piece.span.bytes, into: &span) }
                try output.withOutputRawSpan { span throws(BytesError) in try fragmentless.compressAll(input.span.bytes.extracting(0..<length), into: &span) }
            }
        }
    }

    static func costlyCodes(_ count: Int, seed: UInt64) -> [UInt8] {
        var rng = SplitMix64(seed: seed)
        let inserts = [0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322]
        let copies = [4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30]
        func literal() -> UInt8 {
            var value = Int.random(in: 0...255, using: &rng)
            if Int.random(in: 0..<4, using: &rng) == 0 { value = min(value, Int.random(in: 0...255, using: &rng)) }
            return UInt8(truncatingIfNeeded: value * 167 + 13)
        }
        var bytes = (0..<16_600).map { _ in literal() }
        var saved = 0
        while bytes.count < count {
            let loses = saved > 2_600
            for _ in 0..<(loses ? inserts.suffix(5).randomElement(using: &rng)! : inserts.randomElement(using: &rng)!) {
                bytes.append(literal())
            }
            let copy = loses ? 4 : copies[min(Int.random(in: 0..<12, using: &rng), Int.random(in: 0..<12, using: &rng))]
            let distance = min(bytes.count - 1, 16_383) - Int.random(in: 0..<500, using: &rng)
            for _ in 0..<copy {
                bytes.append(bytes[bytes.count - distance])
            }
            saved += 8 * copy - 30
        }
        return bytes
    }

    // MARK: Sizes

    /// No larger than Google's at the same quality, but for 2%; 8% at quality 3 where the statistics change (one code a category for 256 KB, where
    /// Google's start anew after some 12,000 symbols).
    @Test(arguments: 3...7) // (The bulk set has 8 and 9, on whole files.)
    func sizesAreGoogles(quality: Int) {
        for (name, input, slack) in [("text", SampleBytes.text(200_000, seed: 1), 1.02), ("patchwork", Self.patchwork(900_000, seed: 12), quality == 3 ? 1.08 : 1.02)] {
            let ours = brotliEncodeAll(input, quality: quality).count
            let googles = googleBrotliCompress(input, quality: Int32(quality)).count
            #expect(Double(ours) <= Double(googles) * slack, "\(name), quality \(quality): \(ours) against \(googles)")
        }
    }
}

/// Corpus files, whole and streamed, if the corpus is present (`Tools/corpus fetch`).
@Suite(.bulk) struct BrotliSplitMetablockBulkTests {
    static let files = [
        "silesia/dickens", "silesia/xml", "silesia/x-ray", "silesia/samba", "silesia/mozilla", "silesia/mr", "silesia/nci", "silesia/ooffice",
        "silesia/osdb", "silesia/reymont", "silesia/sao", "silesia/webster", "web/Main.js", "web/Main.css", "web/Main.html", "web/CodeMirror.js",
        "web/Three.js",
    ]

    /// Decoded by all three decoders, and at most 1.5% larger than Google's.
    @Test(.enabled(if: files.allSatisfy { Corpus.file($0) != nil }, "no corpus: Tools/corpus fetch"), arguments: BrotliSplitMetablockTests.qualities)
    func corpus(quality: Int) throws {
        for path in Self.files {
            let input = try [UInt8](Data(contentsOf: #require(Corpus.file(path))))
            let encoded = BrotliSplitMetablockTests.check(input, quality: quality, path)
            let googles = googleBrotliCompress(input, quality: Int32(quality)).count
            #expect(Double(encoded.count) <= Double(googles) * 1.015, "\(path), quality \(quality): \(encoded.count) against \(googles)")
            if input.count < 12_000_000 && quality < 8 {
                let streamed = try brotliEncodeStreaming(input, quality: quality, windowBits: 20, chunk: 1 << 16, outputChunk: 1 << 16)
                BrotliSplitMetablockTests.checkDecodes(streamed, to: input, "\(path), streamed, quality \(quality)")
            }
        }
    }

    /// Any mixture of commands, in every window, many times over.
    @Test(arguments: BrotliSplitMetablockTests.qualities)
    func jumbles(quality: Int) {
        var rng = SplitMix64(seed: 0xB0B + UInt64(quality))
        for round in 0..<2_000 {
            let input = BrotliSplitMetablockTests.jumble(Int.random(in: 1...(round % 50 == 0 ? 700_000 : 20_000), using: &rng), &rng)
            BrotliSplitMetablockTests.check(input, quality: quality, windowBits: 10 + round % 15, "round \(round)")
        }
    }
}
