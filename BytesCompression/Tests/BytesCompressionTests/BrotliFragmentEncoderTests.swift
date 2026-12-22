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

/// Quality 1 through the public API: one-shot calls at windows of 18 bits and up take the fragment encoder (Google's
/// bytes); smaller windows, streams, and the parallel encoder keep the engine.
@Suite struct BrotliQualityOneTests {
    /// `data` through `encoder`'s `compressAll`, reused.
    static func encodeAll(_ encoder: inout BrotliEncoder, _ data: [UInt8]) throws(BytesError) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: BrotliEncoder.maximumCompressedSize(forByteCount: data.count))
        let count = try output.withOutputRawSpan { span throws(BytesError) in
            try encoder.compressAll(data.span.bytes, into: &span)
            return span.byteCount
        }
        return Array(output[..<count])
    }

    /// The window a stream's header declares (RFC 7932, 9.1: WBITS).
    static func declaredWindowBits(_ stream: [UInt8]) -> Int {
        let bits = Int(stream[0]) | Int(stream.count > 1 ? stream[1] : 0) << 8
        guard bits & 1 != 0 else { return 16 }
        let n = bits >> 1 & 7
        if n != 0 { return 17 + n }
        let m = bits >> 4 & 7
        return m == 0 ? 17 : 8 + m
    }

    static let inputs: [(name: String, bytes: [UInt8])] = {
        var inputs = [0, 1, 2, 7, 63, 64, 65, 255, 256, 257, 1000, 1024, 4097, 1 << 16, (1 << 17) + 17].flatMap {
            BrotliFragmentEncoderTests.kinds($0)
        }
        inputs += samples().filter { $0.bytes.count <= 1 << 20 }
        inputs.append(("JSON 1.6 KB", BrotliFragmentSizeReport.json(count: 16)))
        return inputs
    }()

    /// `BrotliEncoder.compressAll` (new and reused, quality 0 and 1) and both forms of `Compressor.compressAll` give
    /// Google's quality 1 bytes, which both decoders read back.
    @Test(arguments: [18, 22, 24])
    func oneShotIsGoogles(windowBits: Int) throws {
        var reused = BrotliEncoder(quality: 1, windowBits: windowBits)
        let format = CompressionFormat.brotli(quality: 1, windowBits: windowBits)
        var compressor = try Compressor(for: format)
        for (name, bytes) in Self.inputs {
            let label = "\(name), \(bytes.count) B, window \(windowBits)"
            let googles = googleBrotliCompress(bytes, quality: 1, windowBits: Int32(windowBits))
            let fresh = brotliEncodeAll(bytes, quality: 1, windowBits: windowBits)
            #expect(fresh == googles, "new encoder: \(label)")
            #expect(brotliEncodeAll(bytes, quality: 0, windowBits: windowBits) == googles, "quality 0: \(label)")
            #expect(try Self.encodeAll(&reused, bytes) == googles, "reused encoder: \(label)")
            #expect(try compressor.compressAll(bytes.span.bytes) == googles, "Compressor, array: \(label)")
            var output = [UInt8](repeating: 0, count: format.maximumCompressedSize(forByteCount: bytes.count))
            let count = try output.withOutputRawSpan { span throws(BytesError) in
                try compressor.compressAll(bytes.span.bytes, into: &span)
                return span.byteCount
            }
            #expect(Array(output[..<count]) == googles, "Compressor, span: \(label)")
            #expect(brotliDecodeAll(fresh) == .decoded(bytes), "Bytes' decoder: \(label)")
            #expect(googleBrotliDecompress(fresh) == .decoded(bytes), "Google's decoder: \(label)")
        }
    }

    /// Windows of 10–17 bits keep the engine (Google's fragment header says 18 there while its calls stay smaller,
    /// and a smaller window is a caller's memory limit): the stream declares the window asked for, and decodes back.
    @Test(arguments: 10...17)
    func smallWindowsKeepTheEngine(windowBits: Int) {
        for (name, bytes) in samples() where bytes.count <= 1 << 20 {
            let ours = brotliEncodeAll(bytes, quality: 1, windowBits: windowBits)
            #expect(Self.declaredWindowBits(ours) == windowBits, "\(name), window \(windowBits)")
            #expect(brotliDecodeAll(ours) == .decoded(bytes), "Bytes' decoder: \(name), window \(windowBits)")
            #expect(googleBrotliDecompress(ours) == .decoded(bytes), "Google's decoder: \(name), window \(windowBits)")
        }
    }

    /// Streams keep the engine at quality 1: all of the input in the call that finishes it gives the engine's one-shot
    /// bytes (`allowsFragments` off), and streams in pieces decode back.
    @Test func streamingKeepsTheEngine() throws {
        for (name, bytes) in samples() where bytes.count <= 1 << 20 {
            var engine = BrotliEncoder(quality: 1)
            engine.allowsFragments = false
            let oneShot = try Self.encodeAll(&engine, bytes)
            let whole = try brotliEncodeStreaming(bytes, quality: 1, windowBits: 22, chunk: max(bytes.count, 1), outputChunk: 1 << 20)
            #expect(whole == oneShot, "\(name): one finishing call")
            let pieces = try brotliEncodeStreaming(bytes, quality: 1, windowBits: 22, chunk: 4096, outputChunk: 333)
            #expect(brotliDecodeAll(pieces) == .decoded(bytes), "Bytes' decoder: \(name), in pieces")
            #expect(googleBrotliDecompress(pieces) == .decoded(bytes), "Google's decoder: \(name), in pieces")
        }
    }

    /// One encoder's calls in turn: one-shot (fragments), a stream (the engine), a stream left unfinished, then
    /// one-shot again; and a `Compressor` alternating quality 1 with 5, 9, and a 16-bit window. Every one-shot at
    /// quality 1 is Google's, every other stream decodes back (and the other qualities' match new encoders').
    @Test func alternatingCalls() throws {
        let text = samples()[2].bytes
        let json = BrotliFragmentSizeReport.json(count: 16)
        let googleText = googleBrotliCompress(text, quality: 1)
        let googleJSON = googleBrotliCompress(json, quality: 1)

        var encoder = BrotliEncoder(quality: 1)
        #expect(try Self.encodeAll(&encoder, text) == googleText, "first one-shot")
        encoder.reset()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        let streamedCount = try buffer.withOutputRawSpan { span throws(BytesError) in
            _ = try encoder.compress(json.span.bytes, into: &span, flush: .flush)
            let progress = try encoder.compress(text.span.bytes, into: &span, flush: .finish)
            #expect(progress.status == .finished)
            return span.byteCount
        }
        #expect(brotliDecodeAll(Array(buffer[..<streamedCount])) == .decoded(json + text), "stream after a one-shot")
        #expect(try Self.encodeAll(&encoder, json) == googleJSON, "one-shot after a stream")
        encoder.reset()
        _ = try buffer.withOutputRawSpan { span throws(BytesError) in
            try encoder.compress(text.span.bytes, into: &span, flush: .flush)
        }
        #expect(try Self.encodeAll(&encoder, text) == googleText, "one-shot after an unfinished stream")
        #expect(try Self.encodeAll(&encoder, json) == googleJSON, "short after long")

        var compressor = Compressor()
        for format in [
            CompressionFormat.brotli(quality: 1), .brotli(quality: 5), .brotli(quality: 1), .brotli(quality: 9), .brotli(quality: 1, windowBits: 16),
            .brotli(quality: 1),
        ] {
            try compressor.reset(for: format)
            for bytes in [text, json] {
                let ours = try compressor.compressAll(bytes.span.bytes)
                guard case let .brotli(quality, windowBits) = format else { continue }
                if quality == 1 && windowBits >= 18 {
                    #expect(ours == googleBrotliCompress(bytes, quality: 1), "\(format), \(bytes.count) B")
                } else {
                    #expect(ours == brotliEncodeAll(bytes, quality: quality, windowBits: windowBits), "\(format), \(bytes.count) B")
                    #expect(brotliDecodeAll(ours) == .decoded(bytes), "\(format), \(bytes.count) B")
                }
            }
            // A stream between one-shots on the same format.
            compressor.reset()
            let count = try buffer.withOutputRawSpan { span throws(BytesError) in
                _ = try compressor.compress(json.span.bytes, into: &span, flush: .finish)
                return span.byteCount
            }
            #expect(brotliDecodeAll(Array(buffer[..<count])) == .decoded(json), "\(format), streamed")
        }
    }
}

/// Quality 1's sizes against Google's quality 1 for each of `BrotliEncoder`'s call shapes, and today's engine one-shot
/// (`allowsFragments` off) beside the fragment encoder. Opt in: `COMPRESSION_REPORT=1 swift test -c release --filter
/// BrotliFragmentSizeReport` prints a tab-separated table: each path's size and its change against Google's (the
/// same window; the parallel encoder's 24 lanes, 256 KB chunks, against Google's one stream).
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

    static let files = ["silesia/x-ray", "web/Main.js", "silesia/dickens"]

    /// Google's quality 1 streamed as `brotliEncodeStreaming` streams: `chunk`-byte pieces, each with `flush`, the last
    /// finishing. The stream's size.
    static func googleStreamedCount(_ data: [UInt8], windowBits: Int32, chunk: Int, flush: BrotliEncoderOperation) -> Int {
        let state = BrotliEncoderCreateInstance(nil, nil, nil)!
        defer { BrotliEncoderDestroyInstance(state) }
        BrotliEncoderSetParameter(state, BROTLI_PARAM_QUALITY, 1)
        BrotliEncoderSetParameter(state, BROTLI_PARAM_LGWIN, UInt32(windowBits))
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        var offset = 0
        repeat {
            let end = min(offset + chunk, data.count)
            let operation = end == data.count ? BROTLI_OPERATION_FINISH : flush
            data[offset..<end].withUnsafeBufferPointer { input in
                var availableIn = input.count
                var nextIn = input.baseAddress
                repeat {
                    var availableOut = buffer.count
                    buffer.withUnsafeMutableBufferPointer { output in
                        var nextOut = output.baseAddress
                        precondition(BrotliEncoderCompressStream(state, operation, &availableIn, &nextIn, &availableOut, &nextOut, nil) == BROTLI_TRUE)
                    }
                    total += buffer.count - availableOut
                } while availableIn > 0 || BrotliEncoderHasMoreOutput(state) == BROTLI_TRUE
                    || (operation == BROTLI_OPERATION_FINISH && BrotliEncoderIsFinished(state) != BROTLI_TRUE)
            }
            offset = end
        } while offset < data.count
        return total
    }

    /// `size` and its change against `reference`.
    static func cell(_ size: Int, against reference: Int) -> String {
        let change = (Double(size) / Double(reference) - 1) * 100
        return "\(size) (\(change >= 0 ? "+" : "")\((change * 100).rounded() / 100)%)"
    }

    @Test(.enabled(if: files.allSatisfy { Corpus.file($0) != nil }, "no corpus: Tools/corpus fetch"))
    func sizes() throws {
        let dickens = try [UInt8](Data(contentsOf: #require(Corpus.file("silesia/dickens"))))
        var inputs: [(String, [UInt8])] = [
            ("dickens 64 B", Array(dickens[65_536..<(65_536 + 64)])), ("dickens 1 KB", Array(dickens[65_536..<(65_536 + 1024)])),
            ("JSON 1.6 KB", Self.json(count: 16)), ("JSON 119 KB", Self.json(count: 1_200)), ("text", samples()[2].bytes),
        ]
        for path in Self.files {
            try inputs.append((path, [UInt8](Data(contentsOf: #require(Corpus.file(path))))))
        }
        var lines = [
            "input\tsize\tGoogle q1\tone-shot (fragment)\tone-shot engine (before)\tstreamed 64 KB (Google streamed)\tstreamed in one call"
                + "\twindow 16 one-shot (Google 16)\twindow 18 flushed per 64 KB (Google streamed)\tparallel 24 lanes",
        ]
        for (name, bytes) in inputs {
            let google = googleBrotliCompress(bytes, quality: 1).count
            let oneShot = brotliEncodeAll(bytes, quality: 1).count
            let engine = brotliEncodeAll(bytes, quality: 1, fragments: false).count
            let streamed = try brotliEncodeStreaming(bytes, quality: 1, windowBits: 22, chunk: 1 << 16, outputChunk: 1 << 16).count
            let whole = try brotliEncodeStreaming(bytes, quality: 1, windowBits: 22, chunk: bytes.count, outputChunk: 1 << 20).count
            let small = brotliEncodeAll(bytes, quality: 1, windowBits: 16).count
            let google16 = googleBrotliCompress(bytes, quality: 1, windowBits: 16).count
            let flushed = try brotliEncodeStreaming(bytes, quality: 1, windowBits: 18, chunk: 1 << 16, outputChunk: 1 << 16, flush: .flush).count
            let googleStreamed = Self.googleStreamedCount(bytes, windowBits: 22, chunk: 1 << 16, flush: BROTLI_OPERATION_PROCESS)
            let googleFlushed = Self.googleStreamedCount(bytes, windowBits: 18, chunk: 1 << 16, flush: BROTLI_OPERATION_FLUSH)
            var parallel = ParallelBrotliEncoder(quality: 1, lanes: 24)
            var output = [UInt8](repeating: 0, count: parallel.maximumCompressedSize(forByteCount: bytes.count))
            let parallelCount = try output.withOutputRawSpan { span throws(BytesError) in
                try parallel.compressAll(bytes.span.bytes, into: &span)
                return span.byteCount
            }
            lines.append(
                [
                    name, "\(bytes.count)", "\(google)", Self.cell(oneShot, against: google), Self.cell(engine, against: google),
                    Self.cell(streamed, against: googleStreamed), Self.cell(whole, against: google), Self.cell(small, against: google16),
                    Self.cell(flushed, against: googleFlushed), Self.cell(parallelCount, against: google),
                ].joined(separator: "\t")
            )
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

#if canImport(Darwin) // It counts instructions with `proc_pid_rusage`.
/// Where quality 1's one-shot crosses from the engine to the fragment encoder: retired instructions per call (the
/// process's, `proc_pid_rusage`; run alone) for each path, reused and new, on text, JSON, and random input, with the
/// engine's size against Google's. Opt in: `COMPRESSION_REPORT=1 swift test -c release --filter
/// BrotliQualityOneCrossoverReport`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["COMPRESSION_REPORT"] != nil))
struct BrotliQualityOneCrossoverReport {
    static func instructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            // Unsafe: `proc_pid_rusage` writes a `rusage_info_v4` into `info`, which is one.
            unsafe pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(result == 0, "proc_pid_rusage")
        return info.ri_instructions
    }

    /// Instructions per one-shot call of `bytes`, over `rounds` calls, the encoder reused or new per call.
    static func perCall(_ bytes: [UInt8], fragments: Bool, reused: Bool, rounds: Int = 2000) -> UInt64 {
        var output = [UInt8](repeating: 0, count: BrotliEncoder.maximumCompressedSize(forByteCount: bytes.count))
        var encoder = BrotliEncoder(quality: 1)
        encoder.allowsFragments = fragments
        _ = try? BrotliQualityOneTests.encodeAll(&encoder, bytes)
        let start = instructions()
        for _ in 0..<rounds {
            output.withOutputRawSpan { span in
                if reused {
                    try! encoder.compressAll(bytes.span.bytes, into: &span)
                } else {
                    var fresh = BrotliEncoder(quality: 1)
                    fresh.allowsFragments = fragments
                    try! fresh.compressAll(bytes.span.bytes, into: &span)
                }
            }
        }
        return (instructions() - start) / UInt64(rounds)
    }

    @Test func crossover() {
        let text = samples()[2].bytes
        let json = BrotliFragmentSizeReport.json(count: 1_200)
        let random = BrotliFragmentEncoderTests.random(1 << 13, seed: 3)
        var lines = ["input\tsize\tengine reused\tfragment reused\tengine new\tfragment new\tengine size\tGoogle size\tengine vs Google"]
        for (name, source) in [("text", text), ("JSON", json), ("random", random)] {
            for size in [64, 128, 256, 512, 1024, 2048, 4096, 8192] {
                let bytes = Array(source.prefix(size))
                let engine = brotliEncodeAll(bytes, quality: 1, fragments: false).count
                let google = googleBrotliCompress(bytes, quality: 1).count
                let change = (Double(engine) / Double(google) - 1) * 100
                let counts = [(false, true), (true, true), (false, false), (true, false)].map {
                    "\(Self.perCall(bytes, fragments: $0.0, reused: $0.1))"
                }
                lines.append(([name, "\(size)"] + counts + ["\(engine)", "\(google)", "\((change * 100).rounded() / 100)%"]).joined(separator: "\t"))
            }
        }
        print(lines.joined(separator: "\n"))
    }
}
#endif
