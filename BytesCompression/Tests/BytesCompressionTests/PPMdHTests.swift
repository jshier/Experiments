import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// unrar's carry-less range decoder (`coder.cpp`, `rdtsc`-free: `low` and `code` absolute, as Subbotin wrote it), the
/// reference the shared decoder (code kept relative to `low`, 7-Zip's form) is checked against.
private struct ReferenceCarrylessDecoder {
    var low: UInt32 = 0
    var code: UInt32 = 0
    var range: UInt32 = 0xFFFF_FFFF
    var position = 0
    let bottom: UInt32
    let input: [UInt8]

    init(_ input: [UInt8], bottom: UInt32) {
        self.input = input
        self.bottom = bottom
        for _ in 0..<4 {
            code = code << 8 | byte()
        }
    }

    mutating func byte() -> UInt32 {
        defer { position += 1 }
        return position < input.count ? UInt32(input[position]) : 0
    }

    /// `GetCurrentCount`.
    mutating func count(_ total: UInt32) -> UInt32 {
        range /= total
        return (code &- low) / range
    }

    /// `GetCurrentShiftCount(14)`.
    mutating func shiftCount() -> UInt32 {
        range >>= 14
        return (code &- low) / range
    }

    /// `Decode` with `LowCount`/`HighCount`.
    mutating func decode(_ lowCount: UInt32, _ highCount: UInt32) {
        low &+= range &* lowCount
        range &*= highCount &- lowCount
    }

    /// `ARI_DEC_NORMALIZE`; false when the range dies (0: the reference would loop for ever).
    mutating func normalize() -> Bool {
        while true {
            if (low ^ (low &+ range)) >= 1 << 24 {
                if range >= bottom { return true }
                range = (0 &- low) & (bottom &- 1)
            }
            if range == 0 { return false }
            code = code << 8 | byte()
            range <<= 8
            low <<= 8
        }
    }
}

@Suite struct PPMdHTests {
    /// Drives the shared carry-less decoder (with `Bottom`) and unrar's through the same random steps on random input:
    /// divisions with random sub-ranges around the count, and binary contexts' halves, normalizing after each.
    static func checkCarryless<Bottom: CarrylessRangeBottom>(_: Bottom.Type, seeds: Range<UInt64>, steps: Int) {
        for seed in seeds {
            var random = SplitMix64(seed: seed)
            let input = (0..<(steps * 4 + 8)).map { _ in UInt8.random(in: 0...255, using: &random) }
            var reference = ReferenceCarrylessDecoder(input, bottom: Bottom.bottom)
            input.withUnsafeBytes { bytes in
                var coder = CarrylessRangeDecoder<Bottom>(input: bytes.baseAddress!)
                unsafe coder.setInput(bytes.baseAddress!, count: bytes.count)
                _ = coder.start()
                for step in 0..<steps {
                    #expect(coder.range == reference.range && coder.code == reference.code &- reference.low, "seed \(seed) step \(step)")
                    #expect(coder.low == reference.low && coder.position == reference.position)
                    guard coder.range == reference.range, coder.code == reference.code &- reference.low else { return }
                    if random.next() & 1 == 0 {
                        let total = UInt32.random(in: 1...min(coder.range, 1 << 16), using: &random)
                        #expect(coder.isDivisible(total))
                        let count = coder.threshold(total)
                        #expect(count == reference.count(total))
                        // The count is past the total only for a stream no encoder made: take what's left.
                        let point = min(count, total &- 1)
                        let start = UInt32.random(in: 0...point, using: &random)
                        let end = UInt32.random(in: (point + 1)...total, using: &random)
                        coder.decode(start, end - start)
                        reference.decode(start, end)
                    } else {
                        let probability = UInt32.random(in: 1..<(1 << 14), using: &random)
                        let size0 = (coder.range >> 14) &* probability
                        let referenceBit = reference.shiftCount() < probability
                        #expect((coder.code < size0) == referenceBit)
                        if coder.code < size0 {
                            coder.decodeBit0(size0)
                            reference.decode(0, probability)
                        } else {
                            coder.decodeBit1(size0)
                            reference.decode(probability, 1 << 14)
                        }
                    }
                    coder.normalize()
                    let alive = reference.normalize()
                    if !alive {
                        // A dead range: both stop at 0, and no total divides it.
                        #expect(coder.range == 0 && !coder.isDivisible(1))
                        return
                    }
                }
            }
        }
    }

    @Test func carrylessDecoderMatchesUnrars() {
        Self.checkCarryless(RARRangeBottom.self, seeds: 0..<64, steps: 2000)
        Self.checkCarryless(BrimstoneRangeBottom.self, seeds: 0..<64, steps: 2000)
    }

    /// `small-ppmd.7z`'s one packed stream (7z's PPMd, order 6), its 929 decoded bytes, and `hello.txt`'s CRC-32
    /// (220 bytes somewhere in them).
    static let smallPPMd: [UInt8]? = {
        guard let url = try? TestData.file(set: "native7z-formats", name: "small-ppmd.7z"), let data = FileManager.default.contents(atPath: url.path(percentEncoded: false)) else { return nil }
        // The signature header (32 bytes), the packed stream, then the (compressed) header: 222 bytes of headers in
        // all, the signature header's included (7-Zip's "Headers Size").
        return Array(data[32..<(data.count - 222 + 32)])
    }()

    static let smallPPMdSize = 929

    /// Decodes up to `limit` symbols of `stream` with a fresh model; nil when the range decoder can't start.
    /// The status is the run status's name: one function drives each coder's model. The model's entry
    /// points are concrete per coder (no generic `package` ones), hence a branch each.
    static func decode(
        _ stream: [UInt8], carryless: Bool, order: Int, memory: UInt32, limit: Int
    ) -> (output: [UInt8], status: String)? {
        stream.withUnsafeBytes { bytes -> ([UInt8], String)? in
            guard let base = bytes.baseAddress else { return nil }
            let room = UnsafeMutableRawBufferPointer.allocate(byteCount: max(limit, 1), alignment: 16)
            defer { room.deallocate() }
            var span = OutputRawSpan(buffer: room, initializedCount: 0)
            let produced: Int
            let status: String
            if carryless {
                var model = PPMdH<CarrylessRangeDecoder<RARRangeBottom>>(memorySize: memory)
                unsafe model.coder.setInput(base, count: bytes.count)
                guard model.coder.start() else { return nil }
                model.start(order: order)
                let run = model.decode(into: &span, count: limit, stoppingAt: .max)
                (produced, status) = (run.produced, "\(run.status)")
            } else {
                var model = PPMdH<SevenZipPPMdRangeDecoder>(memorySize: memory)
                unsafe model.coder.setInput(base, count: bytes.count)
                guard model.coder.start() else { return nil }
                model.start(order: order)
                let run = model.decode(into: &span, count: limit, stoppingAt: .max)
                (produced, status) = (run.produced, "\(run.status)")
            }
            let count = span.finalize(for: room)
            #expect(count == produced)
            return (Array(room[..<count]), status)
        }
    }

    @Test(.enabled(if: smallPPMd != nil, "TestData/native7z-formats is missing: Tools/test-data"))
    func sevenZipStreamDecodes() throws {
        let stream = try #require(Self.smallPPMd)
        let (output, status) = try #require(Self.decode(stream, carryless: false, order: 6, memory: 1 << 16, limit: Self.smallPPMdSize))
        #expect(status == "done" && output.count == Self.smallPPMdSize, "\(status) after \(output.count) bytes of \(stream.count)")
        let found = (0...(output.count - 220)).contains { CRC32.checksum(output.span.bytes.extracting($0..<($0 + 220))) == 0xB9B2_0EF2 }
        #expect(found, "hello.txt's bytes aren't in the decoded stream")
    }

    /// Random and mutated streams through both decoders: every run ends (an error, the end marker, an overrun, or
    /// the symbols asked for) without a trap, the model's debug checks on.
    static func fuzz(seeds: Range<UInt64>, symbols: Int) {
        var statuses: [String: Int] = [:]
        for seed in seeds {
            var random = SplitMix64(seed: seed &* 0x9E37_79B9 &+ 1)
            var stream: [UInt8]
            if let small = smallPPMd, seed & 1 == 0 {
                stream = small
                for _ in 0..<Int.random(in: 1...8, using: &random) {
                    let index = Int.random(in: 0..<stream.count, using: &random)
                    switch random.next() % 4 {
                    case 0: stream[index] ^= UInt8(1) << UInt8(random.next() % 8)
                    case 1: stream[index] = UInt8.random(in: 0...255, using: &random)
                    case 2: stream.removeSubrange(index...)
                    default: stream.insert(UInt8.random(in: 0...255, using: &random), at: index)
                    }
                    if stream.isEmpty { break }
                }
            } else {
                stream = (0..<Int.random(in: 0...4096, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) }
                if !stream.isEmpty, random.next() & 1 == 0 { stream[0] = 0 }
            }
            let order = random.next() & 3 == 0 ? Int.random(in: 2...64, using: &random) : 6
            let memory = UInt32(1) << UInt32.random(in: 11...20, using: &random)
            if let (_, status) = decode(stream, carryless: false, order: order, memory: memory, limit: symbols) {
                statuses["7z \(status)", default: 0] += 1
            }
            if let (_, status) = decode(stream, carryless: true, order: order, memory: memory, limit: symbols) {
                statuses["RAR \(status)", default: 0] += 1
            }
        }
        // Every kind of ending came up.
        #expect(statuses.keys.contains { $0.hasSuffix("invalid") || $0.hasSuffix("endMarker") }, "\(statuses)")
        #expect(statuses.keys.contains { $0.hasSuffix("overrun") }, "\(statuses)")
    }

    @Test func fuzzedStreamsEndWithoutTrapping() {
        Self.fuzz(seeds: 0..<96, symbols: 4096)
    }

    /// `small-ppmd.7z`'s stream and what the model decodes it to directly (`PPMdH` in one run: the reference the
    /// shaped decoder is checked against), its CRC checked by ``sevenZipStreamDecodes()``.
    static let smallPPMdReference: (stream: [UInt8], data: [UInt8])? = {
        guard let stream = smallPPMd,
              let (output, status) = decode(stream, carryless: false, order: 6, memory: 1 << 16, limit: smallPPMdSize),
              status == "done" else { return nil }
        return (stream, output)
    }()
}

/// `PPMd7zDecoder`, the shaped 7z PPMd decoder: input in pieces and a byte at a time, cut at every byte, reset and
/// reused, released, and its memory limit; against the model decoding the whole stream in one run.
@Suite struct PPMd7zDecoderTests {
    static let parameters = PPMd7zParameters(order: 6, memorySize: 1 << 16)

    /// Decodes `input` with `decoder` in pieces (`split`, then the rest) into chunks of `outputChunk` bytes, the last
    /// piece with `.finish`.
    static func decode(
        _ input: ArraySlice<UInt8>, with decoder: inout PPMd7zDecoder, pieces: [Int] = [], outputChunk: Int = 4096
    ) -> Result<[UInt8], BytesError> {
        let stream = Array(input)
        var output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: outputChunk)
        var consumed = 0
        var given = 0
        var piece = 0
        var calls = 0
        while true {
            calls += 1
            guard calls < 1_000_000 else { return .failure(.invalidValue) } // A hang detector.
            if given == consumed {
                given = piece < pieces.count ? min(given + pieces[piece], stream.count) : stream.count
                piece += 1
            }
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
            case .needsOutput: continue
            case .needsInput:
                // A call given input makes progress unless all of it is consumed (the decoder stages it).
                if consumed != given { return .failure(.invalidValue) }
            }
        }
    }

    @Test(.enabled(if: PPMdHTests.smallPPMdReference != nil, "TestData/native7z-formats is missing: Tools/test-data"))
    func piecesMatchTheWhole() throws {
        let (stream, data) = try #require(PPMdHTests.smallPPMdReference)
        var decoder = PPMd7zDecoder()
        for (pieces, chunk) in [([], data.count), ([], 1), ([1, 1, 1, 1, 1, 1], 13), ([7, 19, 100], 4096), ([3, 500], 64)] {
            try decoder.reset(Self.parameters, decodedSize: data.count)
            #expect(Self.decode(stream[...], with: &decoder, pieces: pieces, outputChunk: chunk) == .success(data), "\(pieces), \(chunk)")
            let finished = decoder.isFinished // `#expect` doesn't take a `~Copyable` value's property.
            #expect(finished)
        }
        // A byte at a time through `Decompressor`: nothing held back (the unit is 1: the decoder stages its input).
        let trickled = StreamingUnitTests.trickle(stream, .ppmd7z(Self.parameters, decodedSize: data.count))
        #expect(trickled.error == nil && trickled.output == data)
        #expect(trickled.mostHeld == 0)
    }

    /// The stream cut short and ended there (given in two pieces): it throws `insufficientData` (never a trap or other
    /// output), except
    /// where the range decoder's last bytes aren't needed for the last symbol; then the whole stream on the same
    /// decoder after `reset()`.
    @Test(.enabled(if: PPMdHTests.smallPPMdReference != nil, "TestData/native7z-formats is missing: Tools/test-data"))
    func cutShort() throws {
        let (stream, _) = try #require(PPMdHTests.smallPPMdReference)
        // Every byte at both ends, every 37th between (every byte: the bulk set's).
        try Self.checkCuts(Array(0..<32) + Array(stride(from: 32, to: stream.count - 32, by: 37)) + Array((stream.count - 32)..<stream.count))
    }

    static func checkCuts(_ cuts: [Int]) throws {
        let (stream, data) = try #require(PPMdHTests.smallPPMdReference)
        var decoder = PPMd7zDecoder()
        try decoder.reset(Self.parameters, decodedSize: data.count)
        var finishedShort = 0
        for cut in cuts {
            decoder.reset()
            switch Self.decode(stream[..<cut], with: &decoder, pieces: [cut / 2]) {
            case let .success(output):
                #expect(output == data && cut >= stream.count - 4, "cut at \(cut)")
                finishedShort += 1
            case let .failure(error):
                #expect(error == .insufficientData, "cut at \(cut)")
            }
        }
        #expect(finishedShort <= 4)
        decoder.reset()
        #expect(Self.decode(stream[...], with: &decoder) == .success(data))
    }

    /// One decoder across streams: `reset()` repeats the last stream; an error is thrown again until a reset; a reset
    /// with other parameters (a smaller model in the kept block, then a larger one) decodes; after `releaseMemory()`,
    /// decoding and `reset()` do nothing until a reset with parameters; before any reset, decoding throws.
    @Test(.enabled(if: PPMdHTests.smallPPMdReference != nil, "TestData/native7z-formats is missing: Tools/test-data"))
    func resetAndReuse() throws {
        let (stream, data) = try #require(PPMdHTests.smallPPMdReference)
        var decoder = PPMd7zDecoder()
        var room = [UInt8](repeating: 0, count: 64)
        #expect(throws: BytesError.invalidValue) {
            _ = try room.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(stream.span.bytes, into: &span) }
        }
        try decoder.reset(Self.parameters, decodedSize: data.count)
        #expect(Self.decode(stream[...], with: &decoder, pieces: [100]) == .success(data))
        decoder.reset()
        #expect(Self.decode(stream[...], with: &decoder) == .success(data))
        // Cut short: the error sticks until the next reset.
        decoder.reset()
        #expect(Self.decode(stream[..<200], with: &decoder) == .failure(.insufficientData))
        #expect(throws: BytesError.insufficientData) {
            _ = try room.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(stream.span.bytes, into: &span) }
        }
        decoder.reset()
        #expect(Self.decode(stream[...], with: &decoder) == .success(data))
        // A larger model, then the stream's own size again: the same output (the model starts from its order and size).
        try decoder.reset(PPMd7zParameters(order: 6, memorySize: 1 << 20), decodedSize: 300)
        _ = Self.decode(stream[...], with: &decoder)
        try decoder.reset(Self.parameters, decodedSize: data.count)
        #expect(Self.decode(stream[...], with: &decoder) == .success(data))
        // Released: nothing decodes, `reset()` doesn't bring it back; a reset with parameters does.
        decoder.releaseMemory()
        #expect(throws: BytesError.invalidValue) {
            _ = try room.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(stream.span.bytes, into: &span) }
        }
        decoder.reset()
        #expect(throws: BytesError.invalidValue) {
            _ = try room.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(stream.span.bytes, into: &span) }
        }
        // After a stream that failed too: the failure goes with the memory.
        try decoder.reset(Self.parameters, decodedSize: data.count)
        #expect(Self.decode(stream[..<200], with: &decoder) == .failure(.insufficientData))
        decoder.releaseMemory()
        #expect(throws: BytesError.invalidValue) {
            _ = try room.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(stream.span.bytes, into: &span) }
        }
        try decoder.reset(Self.parameters, decodedSize: data.count)
        #expect(Self.decode(stream[...], with: &decoder) == .success(data))
        // A prefix of the stream at a smaller stated size: exactly that many bytes, the rest of the input staged.
        try decoder.reset(Self.parameters, decodedSize: 500)
        #expect(Self.decode(stream[...], with: &decoder) == .success(Array(data.prefix(500))))
        try decoder.reset(Self.parameters, decodedSize: 0)
        #expect(Self.decode(stream[...], with: &decoder) == .success([]))
    }

    /// Limits and parameters: a model past the limit throws `limitExceeded` before allocating (and the decoder stays
    /// without a stream); parameters outside 7-Zip's are unsupported; properties are read as 7-Zip reads them.
    @Test func limitsAndParameters() throws {
        var decoder = PPMd7zDecoder(maximumMemorySize: (1 << 20) - 1)
        #expect(throws: BytesError.limitExceeded) { try decoder.reset(PPMd7zParameters(order: 6, memorySize: 1 << 20), decodedSize: nil) }
        var room = [UInt8](repeating: 0, count: 16)
        let zeros = [UInt8](repeating: 0, count: 5)
        #expect(throws: BytesError.invalidValue) {
            _ = try room.withOutputRawSpan { span throws(BytesError) in try decoder.decompress(zeros.span.bytes, into: &span) }
        }
        try decoder.reset(PPMd7zParameters(order: 6, memorySize: (1 << 20) - 1), decodedSize: nil)
        for (order, memory) in [(1, 1 << 16), (65, 1 << 16), (6, (1 << 11) - 1), (6, 0xFFFF_FFFF)] {
            #expect(throws: BytesError.unsupported, "\(order), \(memory)") {
                try decoder.reset(PPMd7zParameters(order: order, memorySize: memory), decodedSize: nil)
            }
        }
        #expect(throws: BytesError.invalidValue) { try decoder.reset(Self.parameters, decodedSize: -1) }
        let properties: [UInt8] = [6, 0x00, 0x00, 0x00, 0x01, 0xEE], short: [UInt8] = [6, 0, 0, 1], order1: [UInt8] = [1, 0, 0, 1, 0]
        let read = try PPMd7zParameters(properties: properties.span.bytes)
        #expect(read == PPMd7zParameters(order: 6, memorySize: 1 << 24))
        #expect(throws: BytesError.invalidValue) { _ = try PPMd7zParameters(properties: short.span.bytes) }
        #expect(throws: BytesError.unsupported) { _ = try PPMd7zParameters(properties: order1.span.bytes) }
        #expect(DecompressionFormat.ppmd7z(Self.parameters).maximumUnitByteCount == 1)
    }

    /// A first byte other than 0 can't start the range decoder.
    @Test func badStartThrows() throws {
        var decoder = PPMd7zDecoder()
        try decoder.reset(Self.parameters, decodedSize: 10)
        #expect(Self.decode([1, 0, 0, 0, 0, 0, 0, 0][...], with: &decoder) == .failure(.invalidValue))
    }
}

@Suite(.bulk) struct PPMdHBulkTests {
    @Test func carrylessDecoderMatchesUnrars() {
        PPMdHTests.checkCarryless(RARRangeBottom.self, seeds: 0..<2048, steps: 20000)
        PPMdHTests.checkCarryless(BrimstoneRangeBottom.self, seeds: 0..<2048, steps: 20000)
    }

    @Test func fuzzedStreamsEndWithoutTrapping() {
        PPMdHTests.fuzz(seeds: 0..<4096, symbols: 1 << 16)
    }

    @Test(.enabled(if: PPMdHTests.smallPPMdReference != nil, "TestData/native7z-formats is missing: Tools/test-data"))
    func cutAtEveryByte() throws {
        let count = try #require(PPMdHTests.smallPPMdReference).stream.count
        try PPMd7zDecoderTests.checkCuts(Array(0..<count))
    }
}
