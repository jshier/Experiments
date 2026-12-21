import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import CBrotli
import Foundation
import Testing

/// `data` through the fragment encoder (Google's quality 1, one-shot), with `encoder` reused across calls.
func brotliFragmentEncode(_ data: [UInt8], windowBits: Int = 22, encoder: inout BrotliFragmentEncoder) -> [UInt8] {
    var output = [UInt8](repeating: 0, count: data.count + 5 * (data.count >> 18 + 1) + 16)
    let produced: Int? = output.withUnsafeMutableBytes { buffer in
        var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
        guard (try? encoder.compressAll(data.span.bytes, windowBits: windowBits, into: &span)) != nil else { return nil }
        return span.finalize(for: buffer)
    }
    return Array(output[..<produced!])
}

/// The fragment encoder against Google's quality 1: the same bytes, and both decoders give the input back.
@Suite struct BrotliFragmentEncoderTests {
    /// Text of words from a small vocabulary: matches of many lengths and distances, the last distance repeated.
    static func text(_ count: Int, seed: UInt64) -> [UInt8] {
        let words = [
            "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "sensor", "temperature", "building", "floor",
            "{\"id\":", "\"name\":", ",", "\n", "    ", "compression", "brotli", "fragment", "a", "of", "and", "1234567890",
        ].map { Array($0.utf8) }
        var generator = SplitMix64(seed: seed)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 16)
        while bytes.count < count {
            let value = generator.next()
            bytes += words[Int(value % UInt64(words.count))]
            // Some noise, so not everything matches.
            if value >> 60 == 0 { bytes.append(UInt8(truncatingIfNeeded: value >> 32)) }
            bytes.append(0x20)
        }
        return Array(bytes[..<count])
    }

    static func random(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix64(seed: seed)
        return generator.packedBytes(count)
    }

    /// Each kind of input at `count` bytes: text, random (stored meta-blocks, the whole-call rewind), one byte
    /// repeated, text then random, and random then text.
    static func kinds(_ count: Int) -> [(name: String, bytes: [UInt8])] {
        let half = count / 2
        return [
            ("text", text(count, seed: UInt64(count))),
            ("random", random(count, seed: UInt64(count))),
            ("run", [UInt8](repeating: 0x61, count: count)),
            ("text+random", text(half, seed: 1) + random(count - half, seed: 2)),
            ("random+text", random(half, seed: 3) + text(count - half, seed: 4)),
        ]
    }

    /// Checks one input: Google's bytes, and both decoders' round trips.
    static func check(_ bytes: [UInt8], windowBits: Int = 22, encoder: inout BrotliFragmentEncoder, _ name: String) {
        let ours = brotliFragmentEncode(bytes, windowBits: windowBits, encoder: &encoder)
        let googles = googleBrotliCompress(bytes, quality: 1, windowBits: Int32(windowBits))
        if ours != googles {
            let first = (0..<min(ours.count, googles.count)).first { ours[$0] != googles[$0] } ?? min(ours.count, googles.count)
            Issue.record("\(name), \(bytes.count) B, window \(windowBits): \(ours.count) B against Google's \(googles.count), first difference at \(first)")
        }
        #expect(googleBrotliDecompress(ours) == .decoded(bytes), "Google's decoder: \(name), \(bytes.count) B")
        #expect(brotliDecodeAll(ours) == .decoded(bytes), "Bytes' decoder: \(name), \(bytes.count) B")
    }

    /// Small sizes, every size near the hash table's steps (2^8 through 2^17) and the meta-block size, and the
    /// sizes where the match finder's 16-byte margin and 8-byte loads end.
    static var sizes: [Int] {
        var sizes = Array(0...40) + [63, 64, 65, 255, 256, 257]
        for bits in 9...17 {
            sizes += [(1 << bits) - 1, 1 << bits, (1 << bits) + 1]
        }
        sizes += [(1 << 17) + 16, (1 << 17) + 17, 3 << 16]
        return sizes
    }

    @Test func emptyInput() {
        var encoder = BrotliFragmentEncoder()
        Self.check([], encoder: &encoder, "empty")
    }

    @Test(arguments: [0, 1, 2, 3, 4])
    func everySizeMatchesGoogle(kind: Int) {
        var encoder = BrotliFragmentEncoder()
        for size in Self.sizes {
            let (name, bytes) = Self.kinds(size)[kind]
            Self.check(bytes, encoder: &encoder, name)
        }
    }

    /// Input in more than one call (`1 << windowBits` bytes each), at the smallest window and a larger one.
    @Test(arguments: [18, 20])
    func inputPastTheWindow(windowBits: Int) {
        var encoder = BrotliFragmentEncoder()
        let size = (1 << windowBits) + 5000
        for (name, bytes) in Self.kinds(size) {
            Self.check(bytes, windowBits: windowBits, encoder: &encoder, name)
        }
        // Exactly one window, and one window and a byte.
        Self.check(Self.text(1 << windowBits, seed: 9), windowBits: windowBits, encoder: &encoder, "text, one window")
        Self.check(Self.text((1 << windowBits) + 1, seed: 9), windowBits: windowBits, encoder: &encoder, "text, a window and a byte")
    }

    /// The other windows: one window and a byte (a full call, then a one-byte call), the last call's header and
    /// the stream's end. Windows 23 and 24 (8 and 16 MB, about 7 s in debug) are in the bulk set.
    @Test(arguments: [19, 21])
    func windowAndAByte(windowBits: Int) {
        Self.checkWindowAndAByte(windowBits)
    }

    static func checkWindowAndAByte(_ windowBits: Int) {
        var encoder = BrotliFragmentEncoder()
        check(text((1 << windowBits) + 1, seed: 11), windowBits: windowBits, encoder: &encoder, "text, a window and a byte")
    }

    /// A short input after long ones in the same encoder: nothing of theirs (table entries, buffers' contents)
    /// reaches it.
    @Test func shortAfterLong() {
        var encoder = BrotliFragmentEncoder()
        Self.check(Self.text(1 << 20, seed: 5), encoder: &encoder, "long text")
        Self.check(Self.random(300_000, seed: 6), encoder: &encoder, "long random")
        for size in [1, 17, 100, 1000] {
            Self.check(Self.text(size, seed: 7), encoder: &encoder, "short text")
        }
    }

    @Test func samplesMatchGoogle() {
        var encoder = BrotliFragmentEncoder()
        for (name, bytes) in samples() {
            Self.check(bytes, encoder: &encoder, name)
        }
    }
}

/// Sizes of the benchmark samples with today's quality 1 (the engine) and the fragment encoder (Google's), window 22,
/// for choosing where quality 1 takes the fragment path. Opt in: `COMPRESSION_REPORT=1 swift test -c release --filter
/// BrotliFragmentSizeReport` prints a tab-separated table.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["COMPRESSION_REPORT"] != nil))
struct BrotliFragmentSizeReport {
    /// The benchmarks' API response (`Fixtures.json(count:)`): 16 records are 1.6 KB, 1,200 are 119 KB.
    static func json(count: Int) -> [UInt8] {
        var generator = SplitMix64(seed: UInt64(count))
        var text = "["
        for index in 0..<count {
            if index > 0 { text += "," }
            let temperature = Double(generator.next() % 4000) / 100 - 5
            let active = generator.next() & 1 == 0
            text += #"{"id":\#(index),"name":"sensor-\#(index)","temperature":\#(temperature),"#
            text += #""active":\#(active),"tags":["building-\#(generator.next() % 12)","floor-\#(generator.next() % 30)"]}"#
        }
        return Array((text + "]").utf8)
    }

    static let files = ["web/Main.css", "web/Main.js", "silesia/dickens", "silesia/xml", "silesia/x-ray", "silesia/samba"]

    @Test(.enabled(if: files.allSatisfy { Corpus.file($0) != nil }, "no corpus: Tools/corpus fetch"))
    func sizes() throws {
        var inputs: [(String, [UInt8])] = [("JSON 16", Self.json(count: 16)), ("JSON 1200", Self.json(count: 1_200))]
        for path in Self.files {
            try inputs.append((path, [UInt8](Data(contentsOf: #require(Corpus.file(path))))))
        }
        var fragment = BrotliFragmentEncoder()
        var lines = ["sample\tsize\tengine q1\tfragment q1\tchange"]
        for (name, bytes) in inputs {
            let engine = brotliEncodeAll(bytes, quality: 1).count
            let ours = brotliFragmentEncode(bytes, encoder: &fragment).count
            let change = (Double(ours) / Double(engine) - 1) * 100
            lines.append("\(name)\t\(bytes.count)\t\(engine)\t\(ours)\t\((change * 100).rounded() / 100)%")
        }
        print(lines.joined(separator: "\n"))
    }
}

/// Corpus files whole, at two window sizes, if the corpus is present (`Tools/corpus fetch`).
@Suite(.bulk) struct BrotliFragmentEncoderBulkTests {
    static let files = ["silesia/dickens", "silesia/xml", "silesia/x-ray", "silesia/samba", "silesia/mozilla", "web/Main.js", "web/Main.css"]

    /// The largest windows, one window and a byte (the fast set has 19 and 21).
    @Test(arguments: [23, 24])
    func windowAndAByte(windowBits: Int) {
        BrotliFragmentEncoderTests.checkWindowAndAByte(windowBits)
    }

    @Test(.enabled(if: files.allSatisfy { Corpus.file($0) != nil }, "no corpus: Tools/corpus fetch"), arguments: [18, 22])
    func corpusMatchesGoogle(windowBits: Int) throws {
        var encoder = BrotliFragmentEncoder()
        for path in Self.files {
            let contents = try [UInt8](Data(contentsOf: #require(Corpus.file(path))))
            BrotliFragmentEncoderTests.check(contents, windowBits: windowBits, encoder: &encoder, path)
        }
    }
}
