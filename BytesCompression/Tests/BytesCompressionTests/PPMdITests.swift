import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// 7-Zip's PPMd entries (TestData/nativezip-ppmd: NativeZip's Fixtures/ppmd/make-fixtures.sh), read out of their archives here: the header is `BytesCompression`'s to read,
/// the rest NativeZip's.
enum PPMdZipEntries {
    struct Entry {
        let parameters: PPMdZipParameters
        /// What follows the 2-byte header, the end marker included.
        let stream: [UInt8]
        let size: Int
        let crc32: UInt32
    }

    static let set = "nativezip-ppmd"
    static let isThere = (try? TestData.file(set: set, name: "vectors.tsv")) != nil
    static let missing: Comment = "TestData/nativezip-ppmd is missing: Tools/test-data fetch nativezip-ppmd"

    /// The PPMd entries of `archive`, in order. (7-Zip's local headers have the sizes, but for an entry written to a pipe.)
    static func entries(of archive: String) throws -> [Entry] {
        let data = try [UInt8](Data(contentsOf: TestData.file(set: set, name: archive)))
        func number(_ offset: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) }
        }
        var entries: [Entry] = []
        var position = 0
        while position + 30 <= data.count, number(position, 4) == 0x0403_4B50 {
            let start = position + 30 + number(position + 26, 2) + number(position + 28, 2)
            let end = start + number(position + 18, 4)
            if number(position + 8, 2) == 98 {
                let parameters = try PPMdZipParameters(zipHeader: data.span.bytes.extracting(start..<(start + 2)))
                let crc32 = UInt32(number(position + 14, 4))
                entries.append(Entry(parameters: parameters, stream: Array(data[(start + 2)..<end]), size: number(position + 22, 4), crc32: crc32))
            }
            position = end
        }
        return entries
    }

    /// 7-Zip's binary.bin (order 8, 1 MB, cut off when full).
    static let sample: Entry? = try? entries(of: "o8-x9.zip")[0]
}

@Suite(.enabled(if: PPMdZipEntries.isThere, PPMdZipEntries.missing)) struct PPMdZipDecoderTests {
    typealias Entry = PPMdZipEntries.Entry

    /// Decodes what's left of a stream with `decoder`, given `pieces` bytes at a time (the last with `.finish`), into chunks of `outputChunk` bytes.
    static func decode(
        _ stream: [UInt8], with decoder: inout PPMdZipDecoder, piece: Int = .max, firstPiece: Int? = nil, outputChunk: Int = 1 << 16
    ) -> Result<[UInt8], BytesError> {
        var output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: outputChunk)
        var consumed = 0
        var given = min(firstPiece ?? piece, stream.count)
        while true {
            let flush: TransformFlush = given == stream.count ? .finish : .none
            let progress: TransformProgress
            do throws(BytesError) {
                progress = try chunk.withOutputRawSpan { span throws(BytesError) in
                    try decoder.transform(stream.span.bytes.extracting(consumed..<given), into: &span, flush: flush)
                }
            } catch {
                return .failure(error)
            }
            output += chunk.prefix(progress.produced)
            consumed += progress.consumed
            switch progress.status {
            case .finished: return .success(output)
            case .needsInput:
                // The shape's promise: all of it was taken, and it isn't the end.
                guard consumed == given, flush == .none else { return .failure(.invalidValue) }
                given = min(given.addingReportingOverflow(piece).overflow ? .max : given + piece, stream.count)
            case .needsOutput:
                guard progress.produced > 0 || progress.consumed > 0 else { return .failure(.invalidValue) }
            }
        }
    }

    /// Each entry of `archive` is what 7-Zip compressed: its size and CRC-32.
    static func check(_ archive: String) throws {
        var decoder = PPMdZipDecoder()
        let entries = try PPMdZipEntries.entries(of: archive)
        #expect(!entries.isEmpty)
        for entry in entries {
            try decoder.reset(entry.parameters, decodedSize: entry.size)
            let output = try Self.decode(entry.stream, with: &decoder).get()
            #expect(output.count == entry.size && CRC32.checksum(output.span.bytes) == entry.crc32, "\(archive)")
        }
    }

    @Test(arguments: ["o3-x9.zip", "o8-x5.zip", "o16-x9.zip"])
    func sevenZipEntriesDecode(archive: String) throws {
        try Self.check(archive)
    }

    /// The first bytes of the output, with the input cut at every byte of what they take, and then given a byte at a time into chunks of a byte.
    @Test func everyCut() throws {
        let entry = try #require(PPMdZipEntries.sample)
        let stream = Array(entry.stream.prefix(400))
        var decoder = PPMdZipDecoder()
        try decoder.reset(entry.parameters, decodedSize: 500)
        let whole = try Self.decode(stream, with: &decoder).get()
        #expect(whole.count == 500)
        for cut in 0...stream.count {
            decoder.reset()
            let output = try Self.decode(stream, with: &decoder, firstPiece: cut).get()
            #expect(output == whole, "cut at \(cut)")
        }
        decoder.reset()
        #expect(try Self.decode(stream, with: &decoder, piece: 1, outputChunk: 1).get() == whole)
    }

    /// The staging area's moves, with pieces around its half and more than it holds, and output in odd chunks.
    @Test(arguments: [(1, 4096), (977, 333), (32768, 70001), (65537, 1 << 20)])
    func pieces(piece: Int, outputChunk: Int) throws {
        let entry = try #require(PPMdZipEntries.sample)
        var decoder = PPMdZipDecoder()
        try decoder.reset(entry.parameters, decodedSize: nil)
        let output = try Self.decode(entry.stream, with: &decoder, piece: piece, outputChunk: outputChunk).get()
        #expect(output.count == entry.size && CRC32.checksum(output.span.bytes) == entry.crc32)
    }

    /// 7-Zip ends every entry with the end marker: it's the end without a size, isn't read with the right one, and is an error before a larger one.
    @Test func endMarker() throws {
        let entry = try PPMdZipEntries.entries(of: "small.zip")[0]
        var decoder = PPMdZipDecoder()
        try decoder.reset(entry.parameters, decodedSize: nil)
        let whole = try Self.decode(entry.stream, with: &decoder).get()
        #expect(whole.count == entry.size && CRC32.checksum(whole.span.bytes) == entry.crc32)
        let isFinished = decoder.isFinished
        #expect(isFinished)
        try decoder.reset(entry.parameters, decodedSize: entry.size - 1)
        #expect(try Self.decode(entry.stream, with: &decoder).get() == whole.dropLast())
        try decoder.reset(entry.parameters, decodedSize: entry.size + 1)
        #expect(Self.decode(entry.stream, with: &decoder) == .failure(.invalidValue))
        // The error stays until a reset.
        #expect(Self.decode(entry.stream, with: &decoder) == .failure(.invalidValue))
        try decoder.reset(entry.parameters, decodedSize: 0)
        #expect(try Self.decode([], with: &decoder).get().isEmpty)
    }

    /// Cut short anywhere, it throws, and says why, whether the size is known or not.
    @Test func truncated() throws {
        let entry = try PPMdZipEntries.entries(of: "small.zip")[0]
        var decoder = PPMdZipDecoder()
        for size in [nil, entry.size] {
            for end in Array(0...40) + [entry.stream.count / 2] {
                try decoder.reset(entry.parameters, decodedSize: size)
                #expect(Self.decode(Array(entry.stream.prefix(end)), with: &decoder) == .failure(.insufficientData), "cut at \(end)")
            }
        }
        // The last bytes hold the end marker: without it, the end isn't known.
        try decoder.reset(entry.parameters, decodedSize: nil)
        #expect(Self.decode(entry.stream.dropLast(4), with: &decoder) == .failure(.insufficientData))
    }

    /// Streams after others, longer, shorter, damaged, and with other parameters, decode as with a decoder of their own, their models' memory reused or grown.
    @Test func reuse() throws {
        let archives = ["o16-x9.zip", "small.zip", "o2-x5.zip", "speed-o6-x5.zip", "o16-x5.zip", "small.zip"]
        var decoder = PPMdZipDecoder()
        for (index, archive) in archives.enumerated() {
            let entry = try PPMdZipEntries.entries(of: archive)[0]
            let size = min(entry.size, index.isMultiple(of: 2) ? 30_000 : 1000)
            var own = PPMdZipDecoder()
            try own.reset(entry.parameters, decodedSize: size)
            let expected = try Self.decode(entry.stream, with: &own).get()
            try decoder.reset(entry.parameters, decodedSize: size)
            #expect(try Self.decode(entry.stream, with: &decoder).get() == expected, "\(archive)")
            decoder.reset()
            #expect(try Self.decode(entry.stream, with: &decoder).get() == expected, "\(archive), again")
            if index == 1 { decoder.releaseMemory() }
            decoder.reset()
            _ = Self.decode(Array(entry.stream.prefix(100)), with: &decoder)
        }
    }

    @Test func parameters() throws {
        func header(_ value: UInt16) throws(BytesError) -> PPMdZipParameters {
            let bytes = [UInt8(truncatingIfNeeded: value), UInt8(value >> 8)]
            return try PPMdZipParameters(zipHeader: bytes.span.bytes)
        }
        #expect(try header(0x0001) == PPMdZipParameters(order: 2, memorySize: 1 << 20, restoration: .restart))
        #expect(try header(0x1FFF) == PPMdZipParameters(order: 16, memorySize: 256 << 20, restoration: .cutOff))
        #expect(throws: BytesError.invalidValue) { _ = try header(0x0010) } // order 1
        #expect(throws: BytesError.unsupported) { _ = try header(0x2017) } // freeze
        #expect(throws: BytesError.invalidValue) { _ = try header(0x3017) }
        #expect(throws: BytesError.insufficientData) { _ = try PPMdZipParameters(zipHeader: [UInt8(1)].span.bytes) }

        var decoder = PPMdZipDecoder(maximumMemorySize: 2 << 20)
        #expect(Self.decode([1], with: &decoder) == .failure(.invalidValue)) // no stream
        #expect(throws: BytesError.limitExceeded) { try decoder.reset(PPMdZipParameters(order: 8, memorySize: 3 << 20, restoration: .restart), decodedSize: nil) }
        for (order, memory) in [(1, 1 << 20), (17, 1 << 20), (8, 1 << 19), (8, (1 << 20) + 1), (8, 257 << 20)] {
            #expect(throws: BytesError.unsupported) { try decoder.reset(PPMdZipParameters(order: order, memorySize: memory, restoration: .restart), decodedSize: nil) }
        }
        #expect(throws: BytesError.invalidValue) { try decoder.reset(PPMdZipParameters(order: 8, memorySize: 2 << 20, restoration: .restart), decodedSize: -1) }
        // The range decoder can't start with these.
        try decoder.reset(PPMdZipParameters(order: 8, memorySize: 2 << 20, restoration: .restart), decodedSize: nil)
        #expect(Self.decode([0xFF, 0xFF, 0xFF, 0xFF, 0], with: &decoder) == .failure(.invalidValue))
    }

    /// Through `Decompressor`, whole.
    @Test func throughDecompressor() throws {
        let entry = try #require(PPMdZipEntries.sample)
        var decompressor = Decompressor(maximumDictionarySize: 1 << 20)
        var output = [UInt8](repeating: 0, count: entry.size)
        try decompressor.reset(for: .ppmdZip(entry.parameters))
        let consumed = try output.withOutputRawSpan { span throws(BytesError) in
            try decompressor.decompressAll(entry.stream.span.bytes, into: &span, decodedSize: entry.size)
        }
        #expect(consumed == entry.stream.count && CRC32.checksum(output.span.bytes) == entry.crc32)
        #expect(throws: BytesError.limitExceeded) {
            try decompressor.reset(for: .ppmdZip(PPMdZipParameters(order: 8, memorySize: 2 << 20, restoration: .cutOff)))
        }
    }
}

/// The model alone, in blocks far smaller than ZIP's, which fill all the time.
@Suite struct PPMdITests {
    /// Decodes up to `limit` symbols of `stream` with a fresh model; nil when the range decoder can't start.
    static func decode(_ stream: [UInt8], order: Int, memory: UInt32, restoration: PPMdRestoration, limit: Int) -> (output: [UInt8], status: PPMdRun.Status)? {
        stream.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return nil }
            var model = PPMdI(memorySize: memory)
            unsafe model.coder.setInput(base, count: bytes.count)
            guard model.coder.start() else { return nil }
            model.start(order: order, restoration: restoration)
            var output = [UInt8](repeating: 0, count: limit)
            let run = output.withOutputRawSpan { span in
                model.decode(into: &span, count: limit, stoppingAt: .max)
            }
            return (Array(output.prefix(run.produced)), run.status)
        }
    }

    /// Random and damaged streams, with every order and both restorations, in blocks of 4 KiB to 1 MiB: every run ends without a trap, the model's debug checks of its
    /// memory on. (What a damaged stream decodes to an encoder could have been given, so these are any data's models, filled hundreds of times.)
    static func fuzz(seeds: Range<UInt64>, symbols: Int) {
        var ends: [PPMdRun.Status: Int] = [:]
        for seed in seeds {
            var random = SplitMix64(seed: seed &* 0x9E37_79B9 &+ 1)
            var stream: [UInt8]
            if let sample = PPMdZipEntries.sample, seed % 4 != 0 {
                stream = Array(sample.stream.prefix(symbols))
                for _ in 0..<Int.random(in: 1...8, using: &random) {
                    let index = Int.random(in: 0..<stream.count, using: &random)
                    stream[index] = UInt8.random(in: 0...255, using: &random)
                }
            } else {
                // Bytes from a few values as well as from all: long runs of the same contexts, and none.
                let top = UInt8(1) << UInt8.random(in: 0...7, using: &random)
                stream = (0..<Int.random(in: 1...symbols, using: &random)).map { _ in UInt8.random(in: 0...(top &* 2 &- 1), using: &random) }
            }
            let memory = (UInt32(1) << UInt32.random(in: 12...20, using: &random)) + UInt32.random(in: 0...100, using: &random)
            let order = Int.random(in: 2...16, using: &random)
            if let (_, status) = decode(stream, order: order, memory: memory, restoration: seed & 1 == 0 ? .restart : .cutOff, limit: symbols) {
                ends[status, default: 0] += 1
            }
        }
        // Every kind of ending came up.
        #expect(ends.count >= 3, "\(ends)")
    }

    @Test func fuzzedStreamsEndWithoutTrapping() {
        Self.fuzz(seeds: 0..<128, symbols: 8192)
    }
}

@Suite(.bulk) struct PPMdIBulkTests {
    @Test(.enabled(if: PPMdZipEntries.isThere, PPMdZipEntries.missing), arguments: 2...16, [5, 9])
    func everyOrder(order: Int, level: Int) throws {
        try PPMdZipDecoderTests.check("o\(order)-x\(level).zip")
    }

    @Test(.enabled(if: PPMdZipEntries.isThere, PPMdZipEntries.missing), arguments: [1, 4, 32, 256], [5, 9])
    func everyMemory(megabytes: Int, level: Int) throws {
        try PPMdZipDecoderTests.check("m\(megabytes)-x\(level).zip")
    }

    @Test func fuzzedStreamsEndWithoutTrapping() {
        PPMdITests.fuzz(seeds: 1000..<6000, symbols: 65536)
    }
}
