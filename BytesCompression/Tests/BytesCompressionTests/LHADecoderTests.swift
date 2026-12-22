import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import LHATestArchives
import Testing

/// LHA's static Huffman methods, LHARK's, and LArc's: streams made here for what no writer makes, then lhasa's test
/// archives (22 writers).
@Suite struct LHADecoderTests {
    typealias Symbol = LHATestEncoder.Symbol

    struct Method: Sendable, CustomTestStringConvertible {
        let name: String
        let parameters: LHADecoder.Parameters
        let coding: LHACoding
        let offsetCountBits: Int
        var isLHARK = false
        var window: Int { parameters.historySize }
        var longest: Int { isLHARK ? 514 : 256 }
        var testDescription: String { name }

        func encoder() -> LHATestEncoder { LHATestEncoder(offsetCountBits: offsetCountBits, isLHARK: isLHARK) }
    }

    static let methods = [
        Method(name: "lh5", parameters: .lh5, coding: .lh5, offsetCountBits: 4),
        Method(name: "lh6", parameters: .lh6, coding: .lh6, offsetCountBits: 5),
        Method(name: "lh7", parameters: .lh7, coding: .lh7, offsetCountBits: 5),
        Method(name: "lhx", parameters: .lhx, coding: .lhx, offsetCountBits: 5),
        Method(name: "LHARK", parameters: .lhark, coding: .lhark, offsetCountBits: 6, isLHARK: true),
    ]

    // MARK: Ways to decode

    /// Through the decoder's own window, `chunk` bytes of input and `room` of output at a time.
    static func stream(
        _ packed: [UInt8], _ method: Method, size: Int?, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true, with decoder: inout LHADecoder
    ) throws(BytesError) -> [UInt8] {
        try decoder.reset(method.parameters, decodedSize: size)
        return try stuffItClassicDecode(packed, chunk: chunk, room: room, finishes: finishes, with: &decoder)
    }

    /// Straight into room for exactly the file (or `room`), with bytes after it that must stay as they were.
    static func whole(_ packed: [UInt8], _ method: Method, size: Int?, room: Int? = nil, with decoder: inout LHADecoder) throws(BytesError) -> [UInt8] {
        let room = room ?? size ?? 0
        let guards = 64
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: room + guards, alignment: 16)
        defer { buffer.deallocate() }
        for index in buffer.indices { buffer[index] = 0xEE }
        try decoder.reset(method.parameters, decodedSize: size)
        let part = UnsafeMutableRawBufferPointer(rebasing: buffer[..<room])
        var span = OutputRawSpan(buffer: part, initializedCount: 0)
        defer { #expect(buffer[room...].allSatisfy { $0 == 0xEE }, "Written past the room") }
        do throws(BytesError) {
            _ = try decoder.decompressAll(packed.span.bytes, into: &span)
        } catch {
            _ = span.finalize(for: part)
            throw error
        }
        let count = span.finalize(for: part)
        return Array(buffer[..<count])
    }

    /// Into buffers of `room` bytes after the history, moved between calls.
    static func history(
        _ packed: [UInt8], _ method: Method, size: Int, chunk: Int = .max, room: Int = 1 << 16, with decoder: inout LHADecoder
    ) throws(BytesError) -> [UInt8] {
        try decoder.reset(method.parameters, decodedSize: size)
        var out: [UInt8] = []
        var offset = 0, end = 0
        while true {
            end += min(chunk, packed.count - end)
            let kept = min(out.count, method.window)
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: kept + room, alignment: 16)
            defer { buffer.deallocate() }
            out.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[(out.count - kept)...])) }
            var span = MutableRawSpan(_unsafeBytes: buffer)
            let progress = try decoder.decompress(packed.span.bytes.extracting(offset..<end), into: &span, historyCount: kept)
            offset += progress.consumed
            out += buffer[kept..<(kept + progress.produced)]
            if progress.status == .finished { return out }
            if progress.status == .needsInput, end == packed.count { throw .insufficientData }
            #expect(progress.consumed > 0 || progress.produced > 0 || end - offset < LHADecoder.maximumUnitByteCount)
        }
    }

    /// Every way, for a stream that decodes to `expected`.
    static func check(_ packed: [UInt8], _ method: Method, is expected: [UInt8], _ comment: Comment? = nil, sweeps: Bool = true, with decoder: inout LHADecoder) throws {
        let size = expected.count
        #expect(try whole(packed, method, size: size, with: &decoder) == expected, comment)
        #expect(try whole(packed, method, size: size, room: size + 5000, with: &decoder) == expected, comment)
        #expect(try stream(packed, method, size: size, with: &decoder) == expected, comment)
        #expect(try stream(packed, method, size: nil, with: &decoder) == expected, comment)
        #expect(try history(packed, method, size: size, with: &decoder) == expected, comment)
        guard sweeps else { return }
        for (chunk, room) in [(1, 7), (3, 1), (100, 600), (1000, 33)] {
            #expect(try stream(packed, method, size: size, chunk: chunk, room: room, with: &decoder) == expected, comment)
            #expect(try history(packed, method, size: size, chunk: chunk, room: room, with: &decoder) == expected, comment)
        }
    }

    // MARK: Made streams

    @Test(.timeLimit(.minutes(1)), arguments: methods) func text(_ method: Method) throws {
        var decoder = LHADecoder()
        for shape in LHATestEncoder.Shape.allCases {
            for (count, blockSize) in [(1, 1), (2, 5), (3000, 100), (12000, 4096), (30000, 20000)] {
                let data = SampleBytes.mixed(count, seed: UInt64(count))
                var encoder = method.encoder()
                encoder.blocks(LHATestEncoder.symbols(for: data, window: method.window, longest: method.longest), blockSize: blockSize, shape: shape)
                try Self.check(encoder.finished(), method, is: data, "\(count) bytes, blocks of \(blockSize), \(shape)", sweeps: count <= 3000, with: &decoder)
            }
        }
    }

    /// Codes of one symbol, which take no bits: the level, main, and offset codes, each alone and together.
    @Test(.timeLimit(.minutes(1)), arguments: methods) func singles(_ method: Method) throws {
        var decoder = LHADecoder()
        let runs: [[Symbol]] = [
            [Symbol](repeating: .literal(0x41), count: 5000),
            [Symbol](repeating: .match(length: 9, distance: 3), count: 700),
            [.literal(1), .literal(2), .match(length: 200, distance: 1), .match(length: 3, distance: 1)],
            [.literal(1), .literal(2), .literal(3), .literal(4)],
            [.match(length: 256, distance: 1)],
        ]
        for symbols in runs {
            let expected = LHATestEncoder.expand(symbols)
            for writesSingles in [true, false] {
                var encoder = method.encoder()
                encoder.block(symbols, writesSingles: writesSingles)
                encoder.block([.literal(9), .literal(8)], writesSingles: writesSingles)
                try Self.check(encoder.finished(), method, is: expected + [9, 8], sweeps: expected.count < 2000, with: &decoder)
            }
        }
    }

    /// Blocks of 65,535 symbols and of 65,536, whose count is written as 0 (as LHa for UNIX reads it; lhasa takes it for an
    /// empty block).
    @Test(.timeLimit(.minutes(1))) func blockCounts() throws {
        let method = Self.methods[0]
        var decoder = LHADecoder()
        for count in [65535, 65536] {
            let symbols = (0..<count).map { Symbol.literal(UInt8(truncatingIfNeeded: $0 &* 7 >> 3)) }
            var encoder = method.encoder()
            encoder.block(symbols)
            encoder.block([.literal(1), .match(length: 5, distance: 1)])
            try Self.check(encoder.finished(), method, is: LHATestEncoder.expand(symbols) + [1, 1, 1, 1, 1, 1], sweeps: false, with: &decoder)
        }
        // No input at all behind the header: 65,536 literals of no bits.
        var encoder = method.encoder()
        encoder.block([Symbol](repeating: .literal(0x5A), count: 65536))
        try Self.check(encoder.finished(), method, is: [UInt8](repeating: 0x5A, count: 65536), sweeps: false, with: &decoder)
    }

    /// Every slot of the offset code and every length, near and far, at a cursor past them.
    @Test(.timeLimit(.minutes(1)), arguments: methods) func distancesAndLengths(_ method: Method) throws {
        var decoder = LHADecoder()
        // Literals that tell places apart, past the farthest distance.
        let filler = SampleBytes.random(method.window + 600, seed: 0x1A2B)
        var symbols = filler.map { Symbol.literal($0) }
        var bit = 1
        while bit <= method.window {
            for distance in [bit - 1, bit, bit + 1, bit + bit / 2] where (1...method.window).contains(distance) {
                symbols.append(.match(length: 3 + distance % (method.longest - 3), distance: distance))
            }
            bit <<= 1
        }
        for length in 3...method.longest { symbols.append(.match(length: length, distance: 1 + length * 37 % method.window)) }
        let expected = LHATestEncoder.expand(symbols)
        for shape in LHATestEncoder.Shape.allCases {
            var encoder = method.encoder()
            encoder.blocks(symbols, blockSize: 40000, shape: shape)
            let packed = encoder.finished()
            #expect(try Self.whole(packed, method, size: expected.count, with: &decoder) == expected, "\(shape)")
            #expect(try Self.stream(packed, method, size: expected.count, room: 1 << 15, with: &decoder) == expected, "\(shape)")
            #expect(try Self.history(packed, method, size: expected.count, room: 1 << 18, with: &decoder) == expected, "\(shape)")
        }
    }

    /// Matches before the stream's start read spaces, whole or in part, wherever the output is cut.
    @Test(.timeLimit(.minutes(1)), arguments: methods) func beforeTheStart(_ method: Method) throws {
        var decoder = LHADecoder()
        let symbols: [Symbol] = [
            .match(length: 20, distance: method.window), .literal(0x31), .match(length: 40, distance: 30), .match(length: 256, distance: 100),
            .literal(0x32), .match(length: 10, distance: 11),
        ]
        let expected = LHATestEncoder.expand(symbols)
        #expect(expected.prefix(20).allSatisfy { $0 == 0x20 })
        var encoder = method.encoder()
        encoder.block(symbols)
        try Self.check(encoder.finished(), method, is: expected, with: &decoder)
        // The same in the fast loop: input and room to spare.
        var long = method.encoder()
        let more = symbols + (0..<500).map { Symbol.literal(UInt8(truncatingIfNeeded: $0)) }
        long.block(more)
        try Self.check(long.finished(), method, is: LHATestEncoder.expand(more), sweeps: false, with: &decoder)
    }

    /// A history that isn't all of the stream's output: a match before it is an error, not spaces.
    @Test func shortHistory() throws {
        let method = Self.methods[0]
        var encoder = method.encoder()
        encoder.block((0..<300).map { .literal(UInt8(truncatingIfNeeded: $0)) })
        encoder.block([.match(length: 4, distance: 200)])
        let packed = encoder.finished()
        var decoder = LHADecoder()
        try decoder.reset(method.parameters, decodedSize: 304)
        var buffer = [UInt8](repeating: 0, count: 300)
        var span = buffer.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        let progress = try decoder.decompress(packed.span.bytes, into: &raw, historyCount: 0)
        #expect(progress.produced == 300 && progress.status == .needsOutput)
        #expect(throws: BytesError.invalidValue) {
            _ = try decoder.decompress(packed.span.bytes.extracting(progress.consumed...), into: &raw, historyCount: 100)
        }
    }

    /// A stated size is exact: a stream that goes on past it, in a match, a pair of literals, or its block's next symbols, is a
    /// mismatch, whichever way it's decoded and whatever room there is.
    @Test(arguments: methods) func sizeEndsInsideASymbol(_ method: Method) throws {
        var decoder = LHADecoder()
        let symbols = (0..<200).flatMap { [Symbol.literal(UInt8($0)), .literal(7), .match(length: 100, distance: 2 + $0 % 50)] }
        let expected = LHATestEncoder.expand(symbols)
        var encoder = method.encoder()
        encoder.block(symbols)
        let packed = encoder.finished()
        for size in [1, 2, 3, 50, 102, 103, 104, 105, 1000, 5000, 10203, expected.count - 1] {
            #expect(throws: BytesError.mismatch, "\(size)") { _ = try Self.whole(packed, method, size: size, with: &decoder) }
            #expect(throws: BytesError.mismatch, "\(size)") { _ = try Self.whole(packed, method, size: size, room: size + 2000, with: &decoder) }
            #expect(throws: BytesError.mismatch, "\(size)") { _ = try Self.stream(packed, method, size: size, chunk: 50, room: 90, with: &decoder) }
            #expect(throws: BytesError.mismatch, "\(size)") { _ = try Self.history(packed, method, size: size, room: 700, with: &decoder) }
        }
        #expect(try Self.whole(packed, method, size: 0, with: &decoder) == [])
        #expect(throws: BytesError.insufficientData) { _ = try Self.whole(packed, method, size: expected.count + 1, with: &decoder) }
        #expect(throws: BytesError.insufficientCapacity) { _ = try Self.whole(packed, method, size: expected.count, room: 500, with: &decoder) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: methods) func truncated(_ method: Method) throws {
        var decoder = LHADecoder()
        let data = SampleBytes.mixed(4000, seed: 3)
        for shape in LHATestEncoder.Shape.allCases {
            var encoder = method.encoder()
            encoder.blocks(LHATestEncoder.symbols(for: data, window: method.window), blockSize: 300, shape: shape)
            let packed = encoder.finished()
            for cut in stride(from: 0, to: packed.count - 1, by: 13) {
                let part = Array(packed[..<cut])
                #expect(throws: BytesError.insufficientData) { _ = try Self.whole(part, method, size: data.count, with: &decoder) }
                #expect(throws: BytesError.insufficientData) { _ = try Self.stream(part, method, size: data.count, with: &decoder) }
            }
        }
        // Nothing of the failures stays.
        var encoder = method.encoder()
        encoder.block([.literal(1), .literal(2)])
        #expect(try Self.whole(encoder.finished(), method, size: 2, with: &decoder) == [1, 2])
    }

    /// Codes no encoder makes, and slots past the window, are refused (none may crash or read past a table).
    @Test func invalidCodes() {
        var decoder = LHADecoder()
        let method = Self.methods[2]
        func fails(_ comment: Comment, _ write: (inout LHATestEncoder) -> Void) {
            var encoder = method.encoder()
            write(&encoder)
            for _ in 0..<40 { encoder.write(0x5555, 16) }
            let packed = encoder.finished()
            #expect(throws: BytesError.invalidValue, comment) { _ = try Self.whole(packed, method, size: 1000, with: &decoder) }
            #expect(throws: BytesError.invalidValue, comment) { _ = try Self.stream(packed, method, size: 1000, chunk: 1, room: 1, with: &decoder) }
        }
        fails("a level length of 17") { $0.write(100, 16); $0.write(1, 5); $0.write(7, 3); $0.write(0b1111111111, 10); $0.write(0, 1) }
        fails("an over-subscribed level code") { $0.write(100, 16); $0.write(3, 5); for _ in 0..<3 { $0.write(1, 3) }; $0.write(0, 2) }
        fails("a main length of 28") { $0.write(100, 16); $0.write(0, 5); $0.write(30, 5); $0.write(1, 9) }
        fails("an over-subscribed main code") { $0.write(100, 16); $0.write(0, 5); $0.write(3, 5); $0.write(3, 9) }
        fails("a main symbol past the alphabet") { $0.write(100, 16); $0.write(0, 10); $0.write(0, 9); $0.write(511, 9) }
        fails("a main count past the alphabet") { $0.write(100, 16); $0.write(0, 10); $0.write(511, 9) }
        fails("one offset slot, past the window") { $0.write(100, 16); $0.write(0, 10); $0.write(0, 9); $0.write(300, 9); $0.write(0, 5); $0.write(18, 5) }
        fails("offset slot 30") { $0.write(100, 16); $0.write(0, 10); $0.write(0, 9); $0.write(300, 9); $0.write(0, 5); $0.write(30, 5) }
        // An incomplete code is legal until its missing half is read: one symbol of 1 bit, `0`; the input has a `1`.
        fails("a missing code") { $0.write(100, 16); $0.write(0, 5); $0.write(3, 5); $0.write(1, 9); $0.write(0, 10); $0.write(0b0010, 4) }
    }

    /// Random bytes, and made streams with bits flipped: an error or some output, never a crash or a hang.
    @Test(.timeLimit(.minutes(1)), arguments: methods) func hostileInput(_ method: Method) {
        var decoder = LHADecoder()
        stuffItCheckRandomStreams(seed: 0x14A5, with: &decoder) { try! $0.reset(method.parameters, decodedSize: $1) }
        var rng = SplitMix64(seed: 0xF11B)
        let data = SampleBytes.mixed(3000, seed: 8)
        var encoder = method.encoder()
        encoder.blocks(LHATestEncoder.symbols(for: data, window: method.window), blockSize: 500, shape: .skewed)
        let packed = encoder.finished()
        for _ in 0..<400 {
            var damaged = packed
            for _ in 0..<(1 + rng.next() % 3) { damaged[Int(rng.next() % UInt64(damaged.count))] ^= 1 << UInt8(rng.next() % 8) }
            let one = Result { () throws(BytesError) in try Self.whole(damaged, method, size: data.count, with: &decoder) }
            let two = Result { () throws(BytesError) in try Self.stream(damaged, method, size: data.count, room: 100, with: &decoder) }
            // The same bytes, or both fail.
            #expect((try? one.get()) == (try? two.get()))
        }
    }

    /// Small stated sizes over streams of anything: every way gives the same bytes, or the same error.
    @Test(.timeLimit(.minutes(1)), arguments: methods) func waysAgree(_ method: Method) {
        var decoder = LHADecoder()
        var rng = SplitMix64(seed: 0xA62E)
        for round in 0..<1500 {
            // A made block header, then random bits, which soon hold bits that aren't a code.
            var encoder = method.encoder()
            encoder.block([.literal(UInt8(round & 0xFF)), .literal(2), .literal(3), .match(length: 5, distance: 1), .match(length: 7, distance: 9)], shape: .flat) // Five codes of 3 bits: three are missing.
            var packed = encoder.finished()
            packed[0] = 0xFF // Thousands of symbols.
            packed += rng.bytes(80)
            let size = 1 + Int(rng.next() % 40)
            func result(_ body: () throws(BytesError) -> [UInt8]) -> Result<[UInt8], BytesError> { Result { () throws(BytesError) in try body() } }
            let one = result { () throws(BytesError) in try Self.whole(packed, method, size: size, with: &decoder) }
            let two = result { () throws(BytesError) in try Self.whole(packed, method, size: size, room: 3000, with: &decoder) }
            let three = result { () throws(BytesError) in try Self.stream(packed, method, size: size, with: &decoder) }
            #expect(one == two && two == three, "round \(round), size \(size)")
        }
    }

    /// Methods whose streams say nothing of their end need a size.
    @Test func sizesNeeded() throws {
        var decompressor = Decompressor()
        for coding in [LHACoding.lh1, .lzs, .lz5] {
            #expect(throws: BytesError.invalidValue) { try decompressor.reset(for: .lha(coding)) }
        }
        try decompressor.reset(for: .lha(.lh5))
    }

    @Test func limitsAndResets() throws {
        var small = LHADecoder(maximumWindowSize: 1 << 14)
        #expect(throws: BytesError.limitExceeded) { try small.reset(.lh7, decodedSize: 1) }
        try small.reset(.lh5, decodedSize: 2)
        var encoder = Self.methods[0].encoder()
        encoder.block([.literal(5), .literal(6)])
        let packed = encoder.finished()
        #expect(try stuffItClassicDecode(packed, with: &small) == [5, 6])
        small.reset()
        #expect(try stuffItClassicDecode(packed, with: &small) == [5, 6])
        var decompressor = Decompressor(maximumDictionarySize: 1 << 14)
        #expect(throws: BytesError.limitExceeded) { try decompressor.reset(for: .lha(.lhx, decodedSize: 1)) }
        #expect(throws: BytesError.invalidValue) { try decompressor.reset(for: .lha(.lh5, decodedSize: -1)) }
    }

    // MARK: lhasa's archives

    static func coding(_ file: LHATestFile) -> LHACoding? {
        switch file.method {
        case "-lh1-": .lh1
        case "-lh4-", "-lh5-": .lh5
        case "-lh6-": .lh6
        case "-lh7-": file.isLHARK ? .lhark : .lh7
        case "-lhx-": .lhx
        case "-lzs-": .lzs
        case "-lz5-": .lz5
        default: nil
        }
    }

    static let samples: [URL] = {
        let root = TestData.directory(set: "lha-samples").appending(path: "test/archives")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.filter { !$0.hasDirectoryPath && !$0.lastPathComponent.hasPrefix("README") }.sorted { $0.path() < $1.path() }
    }()

    /// Every compressed file of the sample archives, through `Decompressor` whole and in pieces and `ChunkedDecompressor`,
    /// against its CRC-16.
    @Test(.enabled(if: !samples.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples"), .timeLimit(.minutes(2)))
    func sampleArchives() throws {
        var decompressor = Decompressor(), chunks = ChunkedDecompressor()
        var counts: [LHACoding: Int] = [:]
        for url in Self.samples where url.lastPathComponent != "truncated.lzh" {
            let bytes = try [UInt8](Data(contentsOf: url))
            for file in LHATestFile.files(bytes) {
                // `h2_huge.lzh` is 4 GiB of zeros: NativeLha's bulk tests have it.
                guard let coding = Self.coding(file), file.size < 64 << 20 else { continue }
                counts[coding, default: 0] += 1
                let packed = Array(bytes[file.range])
                let format = DecompressionFormat.lha(coding, decodedSize: file.size)
                try decompressor.reset(for: format)
                let whole = try decompressor.decompressAll(packed.span.bytes, maximumSize: file.size, decodedSize: file.size)
                #expect(CRC16ARC.checksum(whole.span) == file.crc, "\(url.lastPathComponent)")
                for (chunk, room) in [(Int.max, 1 << 20), (1000, 777)] {
                    try decompressor.reset(for: format)
                    let pieces = try stuffItClassicDecode(packed, chunk: chunk, room: room, with: &decompressor)
                    #expect(pieces == whole, "\(url.lastPathComponent), pieces of \(chunk)")
                }
                var crc = CRC16ARC(), count = 0
                try packed.withUnsafeBytes { input in
                    chunks.borrowInput(input)
                    // As if larger than a chunk: the history path (or the window's, for the methods without one).
                    try chunks.start(format, decodedSize: nil)
                    while case let .chunk(bytes, finished) = try chunks.nextChunk(into: count >> 20 & 1) {
                        crc.update(RawSpan(_unsafeBytes: bytes))
                        count += bytes.count
                        if finished { break }
                    }
                }
                #expect(crc.value == file.crc && count == file.size, "\(url.lastPathComponent), chunks")
            }
        }
        for coding in [LHACoding.lh1, .lh5, .lh6, .lh7, .lhx, .lhark, .lzs, .lz5] {
            #expect(counts[coding, default: 0] > 1, "\(coding)")
        }
    }

    // MARK: LArc

    @Test(.enabled(if: !samples.isEmpty, "no LHA samples: Tools/test-data fetch lha-samples"), .timeLimit(.minutes(1)))
    func larcPieces() throws {
        var decoder = LArcDecoder()
        let root = TestData.directory(set: "lha-samples").appending(path: "test/archives")
        for (path, method) in [("larc333/lz5.lzs", LArcDecoder.Method.lz5), ("larc333/initial.lzs", .lz5), ("generated/lzs/lzs.lzs", .lzs)] {
            let bytes = try [UInt8](Data(contentsOf: root.appending(path: path)))
            let file = try #require(LHATestFile.files(bytes).first)
            let packed = Array(bytes[file.range])
            decoder.reset(method, decodedSize: file.size)
            let whole = try stuffItClassicDecode(packed, with: &decoder)
            #expect(CRC16ARC.checksum(whole.span) == file.crc)
            for (chunk, room) in [(1, 7), (7, 1), (100, 3)] {
                decoder.reset()
                #expect(try stuffItClassicDecode(packed, chunk: chunk, room: room, with: &decoder) == whole)
            }
            for cut in stride(from: 0, to: packed.count - 1, by: 97) {
                decoder.reset()
                #expect(throws: BytesError.insufficientData) { _ = try stuffItClassicDecode(Array(packed[..<cut]), with: &decoder) }
            }
            decoder.reset(method, decodedSize: 100)
            #expect(try stuffItClassicDecode(packed, with: &decoder) == Array(whole.prefix(100)))
        }
        for method in [LArcDecoder.Method.lz5, .lzs] {
            stuffItCheckRandomStreams(seed: 0x1A2C, with: &decoder) { $0.reset(method, decodedSize: $1) }
        }
    }
}

@Suite(.bulk) struct LHABulkTests {
    static let large = TestData.directory(set: "lha-large")

    /// Silesia as LHa for UNIX wrote it, every method, whole, in chunks, and through the window.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: large.path(percentEncoded: false)), "no large LHA archives: Tools/test-data fetch lha-large"))
    func silesia() throws {
        var decompressor = Decompressor()
        for name in ["silesia-lh1", "silesia-lh5", "silesia-lh6", "silesia-lh7", "small-lh5"] {
            let bytes = try [UInt8](Data(contentsOf: Self.large.appending(path: "\(name).lzh")))
            let files = LHATestFile.files(bytes)
            #expect(files.count >= 2)
            for file in files {
                guard let coding = LHADecoderTests.coding(file) else { continue }
                let packed = Array(bytes[file.range])
                try decompressor.reset(for: .lha(coding, decodedSize: file.size))
                let whole = try decompressor.decompressAll(packed.span.bytes, maximumSize: file.size, decodedSize: file.size)
                #expect(CRC16ARC.checksum(whole.span) == file.crc, "\(name)")
                try decompressor.reset(for: .lha(coding, decodedSize: file.size))
                #expect(try stuffItClassicDecode(packed, chunk: 5000, room: 70000, with: &decompressor) == whole, "\(name)")
            }
        }
    }

    /// Every chunk and room of a small stream.
    @Test func everyChunkAndRoom() throws {
        var decoder = LHADecoder()
        for method in LHADecoderTests.methods {
            let data = SampleBytes.mixed(1500, seed: 77)
            var encoder = method.encoder()
            encoder.blocks(LHATestEncoder.symbols(for: data, window: method.window, longest: method.longest), blockSize: 90, shape: .skewed)
            let packed = encoder.finished()
            for chunk in 1...70 {
                for room in 1...70 {
                    #expect(try LHADecoderTests.stream(packed, method, size: data.count, chunk: chunk, room: room, with: &decoder) == data)
                }
            }
        }
    }
}
