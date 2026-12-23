import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Foundation
import LHATestArchives
import PKZIPTestArchives
import Testing

/// PKZIP 1's methods: streams made here for what no archive has, then hwzip's (the zip-legacy set).
@Suite struct PKZIPDecoderTests {
    typealias Symbol = LHATestEncoder.Symbol

    static let implodes: [PKZIPCoding] = [
        .implode(has8KWindow: false, hasLiteralTree: false), .implode(has8KWindow: false, hasLiteralTree: true),
        .implode(has8KWindow: true, hasLiteralTree: false), .implode(has8KWindow: true, hasLiteralTree: true),
    ]
    static let codings: [PKZIPCoding] = [.shrink] + (1...4).map { .reduce(level: $0) } + implodes

    /// Through the decoder itself, `chunk` bytes of input and `room` of output at a time.
    static func stream(
        _ packed: [UInt8], _ coding: PKZIPCoding, size: Int, chunk: Int = .max, room: Int = 1 << 16, finishes: Bool = true, with decoder: inout PKZIPDecoder
    ) throws(BytesError) -> [UInt8] {
        try decoder.reset(coding, decodedSize: size)
        return try stuffItClassicDecode(packed, chunk: chunk, room: room, finishes: finishes, with: &decoder)
    }

    /// Every way, for a stream that decodes to `expected`.
    static func check(_ packed: [UInt8], _ coding: PKZIPCoding, is expected: [UInt8], _ label: String, sweeps: Bool = true, with decoder: inout PKZIPDecoder) throws {
        let size = expected.count
        try StreamedDecoding.checkAll(packed, .pkzip(coding, decodedSize: size), expected: expected, "\(coding), \(label)")
        #expect(try StreamedDecoding.borrowed(packed, .pkzip(coding, decodedSize: size), decodedSize: size) == expected, "\(coding), \(label)")
        #expect(try stream(packed, coding, size: size, finishes: false, with: &decoder) == expected, "\(coding), \(label)")
        guard sweeps else { return }
        for (chunk, room) in [(1, 7), (3, 1), (100, 600), (1000, 33)] {
            #expect(try stream(packed, coding, size: size, chunk: chunk, room: room, with: &decoder) == expected, "\(coding), \(label), \(chunk) in, \(room) out")
            #expect(try stream(packed, coding, size: size, chunk: chunk, room: room, finishes: false, with: &decoder) == expected, "\(coding), \(label)")
        }
    }

    // MARK: Made streams

    @Test(.timeLimit(.minutes(1)), arguments: codings) func made(_ coding: PKZIPCoding) {
        var decoder = PKZIPDecoder()
        let inputs: [(String, [UInt8])] = [
            ("one byte", [7]), ("two", [7, 7]), ("escapes", [UInt8](repeating: 144, count: 2) + [0, 144, 1, 144, 144]),
            ("zeros", StreamedSamples.zeros(3000)), ("runs", LZSamples.periodic(3000, period: 3, seed: 1)), ("mixed", SampleBytes.mixed(3000, seed: 2)),
            ("random", SampleBytes.random(900, seed: 3)), ("every byte", (0...255).map { UInt8($0) }),
        ]
        for (label, data) in inputs {
            for reachesBack in [false, true] {
                #expect(throws: Never.self, "\(label)") { try Self.check(PKZIPTestEncoder.encode(data, as: coding, reachesBack: reachesBack), coding, is: data, label, with: &decoder) }
            }
        }
        // Past the window's size, and Shrink's table's: cleared many times over.
        for (label, data) in [
            ("long", CabinetSamples.data(150_000, reach: 8192, seed: 5)), ("long text", SampleBytes.text(100_000, seed: 6)), ("long zeros", StreamedSamples.zeros(200_000)),
        ] {
            #expect(throws: Never.self, "\(label)") { try Self.check(PKZIPTestEncoder.encode(data, as: coding), coding, is: data, label, sweeps: false, with: &decoder) }
        }
    }

    /// Codes of up to 16 bits, and the shortest and longest matches at the nearest and farthest distances.
    @Test(.timeLimit(.minutes(1)), arguments: implodes) func implodeEdges(_ coding: PKZIPCoding) throws {
        guard case let .implode(has8KWindow, hasLiteralTree, _) = coding else { return }
        let minimum = hasLiteralTree ? 3 : 2, window = has8KWindow ? 8192 : 4096
        var symbols: [Symbol] = [.match(length: minimum, distance: window), .match(length: minimum, distance: 1)]
        for byte in 0...255 { symbols.append(.literal(UInt8(byte))) }
        for length in [minimum, minimum + 1, 15, 16, 17, 18, minimum + 62, minimum + 63, minimum + 64, minimum + 318] {
            for distance in [1, 2, 7, 8, 9, 15, 16, 17, 63, 64, 65, 128, 129, 1000, window - 1, window] { symbols.append(.match(length: length, distance: distance)) }
        }
        let expected = LHATestEncoder.expand(symbols, before: 0)
        var decoder = PKZIPDecoder()
        for shape in LHATestEncoder.Shape.allCases {
            let packed = PKZIPTestEncoder.implode(symbols, has8KWindow: has8KWindow, hasLiteralTree: hasLiteralTree, minimum: minimum, shape: shape)
            try Self.check(packed, coding, is: expected, "\(shape)", with: &decoder)
        }
    }

    /// Every size of set, and matches at each level's ends.
    @Test(.timeLimit(.minutes(1)), arguments: 1...4) func reduceEdges(_ level: Int) throws {
        let window = 256 << level, longFirst = 1 << (8 - level) - 1
        var symbols: [Symbol] = [.match(length: 3 + longFirst + 255, distance: window), .literal(144), .match(length: 4, distance: 1)]
        for byte in 0...255 { symbols += [.literal(UInt8(byte)), .literal(144)] }
        for length in [4, 5, 16, 17, 2 + longFirst, 3 + longFirst, 4 + longFirst, 3 + longFirst + 144] {
            for distance in [1, 2, 9, 17, 145, 256, 257, window - 1, window] where distance <= window { symbols.append(.match(length: length, distance: distance)) }
        }
        let expected = LHATestEncoder.expand(symbols, before: 0)
        var decoder = PKZIPDecoder()
        for size in 0...32 {
            try Self.check(PKZIPTestEncoder.reduce(symbols, level: level, setSize: size), .reduce(level: level), is: expected, "sets of \(size)", sweeps: size % 8 == 1, with: &decoder)
        }
    }

    /// Shrink's strings after its table is cleared, those whose prefix went included.
    @Test(.timeLimit(.minutes(1))) func shrinkClears() throws {
        let clear = [256, 2]
        let good: [(codes: [Int], text: String)] = [
            ([65, 257, 258], "AAAAAA"), // Each code its own string, not yet added.
            // 257 AB, 258 BC, 259 BCB: all go. Then 257 is 258's string and D, but there's no 258 until E adds it, DE.
            ([65, 66, 67, 258] + clear + [68, 69, 257], "ABCBCDEDED"),
            // 258 is the next to be added, DD: 257 is DDD.
            ([65, 66, 67, 258] + clear + [68, 257], "ABCBCDDDD"),
            // The string before goes, and the next is added at its code: never valid, but the one after is.
            ([65, 66, 257] + clear + [67, 68, 258], "ABABCDCD"),
            // A prefix stays: 257 (AB), of 259 (ABC); 258 (BA) goes and is ABD's.
            ([65, 66, 257, 67] + clear + [257, 68, 258], "ABABCABDCA"),
            // Clearing at the start and twice over changes nothing.
            (clear + [65] + clear + clear + [66, 257], "ABAB"),
        ]
        var decoder = PKZIPDecoder()
        for (codes, text) in good {
            // After a stream whose table was cleared, and one whose wasn't.
            for before in [[65, 66] + clear + [67], [65, 66, 67, 68, 69]] {
                _ = try? Self.stream(PKZIPTestEncoder.codes(before), .shrink, size: 100, with: &decoder)
                try Self.check(PKZIPTestEncoder.codes(codes), .shrink, is: Array(text.utf8), "\(codes)", with: &decoder)
            }
        }
        for codes in [
            [257], [300], [65, 258], [65, 66, 259], [256, 0], [256, 3], [65, 66, 257] + clear + [257], [65, 66, 257] + clear + [67, 257],
            [65, 66, 67, 258] + clear + [258], [65, 66] + clear + [258],
        ] {
            #expect(throws: BytesError.invalidValue, "\(codes)") { _ = try Self.stream(PKZIPTestEncoder.codes(codes + [65, 65]), .shrink, size: 50, with: &decoder) }
        }
        // Wider than 13 bits.
        var bits: [UInt8] = []
        for width in 9...13 { bits += (0..<2).flatMap { bit in (0..<width).map { UInt8((bit == 0 ? 256 : 1) >> $0 & 1) } } }
        let packed = stride(from: 0, to: bits.count, by: 8).map { at in bits[at..<min(at + 8, bits.count)].enumerated().reduce(UInt8(0)) { $0 | $1.element << $1.offset } }
        #expect(throws: BytesError.invalidValue) { _ = try Self.stream(packed, .shrink, size: 50, with: &decoder) }
    }

    /// PKZIP 1.01 and 1.02's lengths: another coding where the window's flag and the literal code's differ.
    @Test(.timeLimit(.minutes(1)), arguments: implodes) func pkzip101(_ coding: PKZIPCoding) throws {
        guard case let .implode(has8KWindow, hasLiteralTree, _) = coding else { return }
        let old = PKZIPCoding.implode(has8KWindow: has8KWindow, hasLiteralTree: hasLiteralTree, hasPKZIP101Lengths: true)
        let data = SampleBytes.text(20000, seed: 9)
        let packed = PKZIPTestEncoder.encode(data, as: old)
        var decoder = PKZIPDecoder()
        try Self.check(packed, old, is: data, "PKZIP 1.01", with: &decoder)
        if has8KWindow == hasLiteralTree {
            #expect(packed == PKZIPTestEncoder.encode(data, as: coding))
        } else {
            #expect(throws: BytesError.self) { _ = try Self.stream(packed, coding, size: data.count, with: &decoder) }
        }
    }

    /// Random codes with clears after few strings and after many, in turn, against the format done plainly.
    @Test(.timeLimit(.minutes(1))) func shrinkAgainstPlain() throws {
        var random = SplitMix64(seed: 0x5348_5249)
        var decoder = PKZIPDecoder()
        for round in 0..<24 {
            var plain = PlainShrink()
            var codes: [Int] = []
            var expected: [UInt8] = []
            for _ in 0..<(1 + round % 12) {
                for _ in 0..<[3, 40, 130, 600, 1500, 9000][Int(random.next() % 6)] {
                    guard let code = plain.usable(random.next()) else { continue }
                    codes.append(code)
                    expected += plain.decode(code)
                }
                for _ in 0..<(1 + random.next() % 4) {
                    codes += [256, 2]
                    plain.clear()
                }
            }
            codes.append(65)
            expected += plain.decode(65)
            let packed = PKZIPTestEncoder.shrinkCodes(codes)
            for (chunk, room) in [(Int.max, 1 << 16), (997, 4001)] {
                #expect(try Self.stream(packed, .shrink, size: expected.count, chunk: chunk, room: room, with: &decoder) == expected, "round \(round)")
            }
        }
    }

    /// Shrink's table as APPNOTE has it: prefixes and last bytes, walked each time.
    struct PlainShrink {
        var prefixes = [Int?](repeating: nil, count: 8192), bytes = [UInt8](repeating: 0, count: 8192)
        var free = Array(257..<8192), taken = 0, previous: Int?
        var next: Int? { taken < free.count ? free[taken] : nil }

        func string(_ code: Int) -> [UInt8]? {
            var code = code, string: [UInt8] = []
            while code > 256 {
                guard let prefix = prefixes[code], prefix != code else { return nil }
                string.append(bytes[code])
                code = prefix
            }
            return (string + [UInt8(code)]).reversed()
        }

        /// A code that decodes now, by `choice`: a byte, a string (long ones at times, so they grow), or the one about to be added.
        func usable(_ choice: UInt64) -> Int? {
            guard let previous, choice % 8 > 2 else { return Int(choice >> 8 & 0xFF) }
            if choice % 8 == 3, let next, string(previous) != nil, prefixes[next] == nil { return next }
            let code = 257 + Int(choice >> 8) % (choice % 8 == 4 ? 7935 : 300)
            guard let string = string(code), string.count < 200 else { return nil }
            return code
        }

        mutating func decode(_ code: Int) -> [UInt8] {
            guard let before = previous else {
                previous = code
                return string(code)!
            }
            let next = next
            if code == next { (prefixes[code], bytes[code]) = (before, string(before)![0]) }
            let result = string(code)!
            if let next { (prefixes[next], bytes[next]) = (before, result[0]) }
            taken += 1
            previous = code
            return result
        }

        mutating func clear() {
            let used = Set(prefixes.compactMap(\.self))
            free = (257..<8192).filter { !used.contains($0) }
            taken = 0
            for code in free { prefixes[code] = nil }
        }
    }

    /// A stream of little but clears returns now and then, from its start or after some output.
    @Test(.timeLimit(.minutes(1))) func clearsWithoutOutput() throws {
        // Eight codes of 9 bits are 9 bytes.
        let clears = [[UInt8]](repeating: PKZIPTestEncoder.codes([256, 2, 256, 2, 256, 2, 256, 2]), count: 1000).flatMap(\.self)
        let packed = clears + PKZIPTestEncoder.codes([UInt8](repeating: 65, count: 8).map(Int.init)) + clears + PKZIPTestEncoder.codes([66, 257])
        let text = Array("AAAAAAAABAB".utf8)
        var decoder = PKZIPDecoder()
        decoder.silentInput = 4000
        try decoder.reset(.shrink, decodedSize: text.count)
        var output: [UInt8] = [], consumed = 0, pauses = 0
        while true {
            var room = [UInt8](repeating: 0, count: 100)
            let progress = try room.withOutputRawSpan { span throws(BytesError) in
                try decoder.decompress(packed.span.bytes.extracting(consumed..<packed.count), into: &span)
            }
            consumed += progress.consumed
            output += room.prefix(progress.produced)
            if progress.status == .finished { break }
            #expect(progress.status == .needsOutput && progress.consumed > 0 && progress.consumed < 9100)
            pauses += 1
        }
        #expect(output == text && pauses == 3)
        try StreamedDecoding.checkAll(packed, .pkzip(.shrink, decodedSize: text.count), expected: text, "clears")
        // Whole, it goes on by itself.
        output = []
        try output.append(writingUpTo: 100) { (span: inout OutputRawSpan) throws(BytesError) in _ = try decoder.decompressAll(packed.span.bytes, into: &span) }
        #expect(output == text)
    }

    // MARK: Damaged streams

    @Test(.timeLimit(.minutes(1)), arguments: codings) func cutShort(_ coding: PKZIPCoding) throws {
        let data = SampleBytes.mixed(600, seed: 11)
        let packed = PKZIPTestEncoder.encode(data, as: coding)
        var decoder = PKZIPDecoder()
        for cut in 0..<(packed.count - 1) {
            for chunk in [Int.max, 97] {
                #expect(throws: BytesError.insufficientData) { _ = try Self.stream(Array(packed[..<cut]), coding, size: data.count, chunk: chunk, with: &decoder) }
            }
        }
        #expect(try Self.stream([], coding, size: 0, with: &decoder) == [])
        // A size the stream passes, but for one where a symbol ends; and one it doesn't reach.
        for size in [1, 100, 599] {
            let decoded = Result { () throws(BytesError) in try Self.stream(packed, coding, size: size, with: &decoder) }
            #expect(decoded == .success(Array(data[..<size])) || decoded == .failure(.mismatch), "\(size)")
        }
        let runs = StreamedSamples.zeros(1000)
        #expect(throws: BytesError.mismatch) { _ = try Self.stream(PKZIPTestEncoder.encode(runs, as: coding), coding, size: 999, with: &decoder) }
        #expect(throws: BytesError.insufficientData) { _ = try Self.stream(packed, coding, size: .max, with: &decoder) }
        #expect(try Self.stream(packed, coding, size: data.count, with: &decoder) == data)
    }

    /// Bits flipped, and random bytes: decoded or refused, and the same whole or a piece at a time.
    @Test(.timeLimit(.minutes(1)), arguments: codings) func damaged(_ coding: PKZIPCoding) {
        var random = SplitMix64(seed: 0x5A49_5031)
        var decoder = PKZIPDecoder()
        let data = SampleBytes.mixed(20000, seed: 12)
        let packed = PKZIPTestEncoder.encode(data, as: coding)
        for round in 0..<200 {
            var bytes = packed
            if round % 4 == 0 {
                bytes = SampleBytes.random(400, seed: UInt64(round))
            } else {
                for _ in 0...(round % 3) { bytes[Int(random.next() % UInt64(bytes.count))] ^= 1 << UInt8(random.next() % 8) }
            }
            let whole = Result { () throws(BytesError) in try Self.stream(bytes, coding, size: data.count, with: &decoder) }
            let pieces = Result { () throws(BytesError) in try Self.stream(bytes, coding, size: data.count, chunk: 311, room: 577, with: &decoder) }
            #expect(whole == pieces, "round \(round)")
        }
    }

    /// Input that ends where the memory does, whole and cut at every place: a read past it faults.
    @Test(.timeLimit(.minutes(1)), arguments: codings) func inputAtAPagesEnd(_ coding: PKZIPCoding) throws {
        let region = GuardedRegion()
        let data = SampleBytes.mixed(1500, seed: 13)
        let packed = PKZIPTestEncoder.encode(data, as: coding)
        var decoder = PKZIPDecoder()
        for count in 0...packed.count {
            let input = region.buffer(count, atEnd: true)
            input.copyBytes(from: packed[..<count])
            try decoder.reset(coding, decodedSize: data.count)
            var room = [UInt8](repeating: 0, count: data.count)
            let progress = try room.withOutputRawSpan { span throws(BytesError) in
                try decoder.decompress(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(input)), into: &span)
            }
            #expect(progress.status == (count == packed.count ? .finished : .needsInput) || count == packed.count - 1)
            #expect(room[..<progress.produced].elementsEqual(data[..<progress.produced]) && count - progress.consumed < PKZIPDecoder.maximumUnitByteCount)
        }
    }

    @Test func refusedHeaders() throws {
        var decoder = PKZIPDecoder()
        let coding = PKZIPCoding.implode(has8KWindow: true, hasLiteralTree: false)
        let flat: [UInt8] = [3, 0xF5, 0xF5, 0xF5, 0xF5]
        // Too many symbols, too few, over-subscribed, and not full; then more bytes than symbols.
        let bad: [[UInt8]] = [
            [4, 0xF5, 0xF5, 0xF5, 0xF5, 0x05], [2, 0xF5, 0xF5, 0xF5], [3, 0xF5, 0xF5, 0xF5, 0xF4], [3, 0xF5, 0xF5, 0xF5, 0xF6], [64] + [UInt8](repeating: 5, count: 65),
        ]
        for code in bad {
            #expect(throws: BytesError.invalidValue, "\(code)") { _ = try Self.stream(code + flat + [0, 0, 0, 0], coding, size: 9, with: &decoder) }
            #expect(throws: BytesError.invalidValue, "\(code)") { _ = try Self.stream(flat + code + [0, 0, 0, 0], coding, size: 9, with: &decoder) }
        }
        // A Reduce set of 33, and a place past a set of three.
        #expect(throws: BytesError.invalidValue) { _ = try Self.stream([UInt8](repeating: 33, count: 400), .reduce(level: 1), size: 9, with: &decoder) }
        var past = PKZIPTestEncoder.reduce([.literal(1), .literal(0), .literal(2), .literal(0), .literal(3), .literal(0)], level: 1, setSize: 3)
        let sound = past
        #expect(try Self.stream(past, .reduce(level: 1), size: 6, with: &decoder) == [1, 0, 2, 0, 3, 0])
        // The first byte's place, just after the sets: 0's are 1, 2, and 3's places, and 3 is past them.
        let setBits = 256 * 6 + 8 * (3 + 1 + 1 + 1)
        past[setBits / 8] |= 0b110 << UInt8(setBits % 8)
        #expect(past != sound && setBits % 8 < 6)
        #expect(throws: BytesError.invalidValue) { _ = try Self.stream(past + [0, 0, 0, 0], .reduce(level: 1), size: 6, with: &decoder) }

        #expect(throws: BytesError.invalidValue) { try decoder.reset(.reduce(level: 0), decodedSize: 1) }
        #expect(throws: BytesError.invalidValue) { try decoder.reset(.reduce(level: 5), decodedSize: 1) }
        var small = PKZIPDecoder(maximumWindowSize: 4096)
        try small.reset(.implode(has8KWindow: false, hasLiteralTree: true), decodedSize: 1)
        #expect(throws: BytesError.limitExceeded) { try small.reset(.implode(has8KWindow: true, hasLiteralTree: true), decodedSize: 1) }
        var decompressor = Decompressor()
        #expect(throws: BytesError.invalidValue) { try decompressor.reset(for: .pkzip(.shrink)) }
        #expect(throws: BytesError.invalidValue) { try decompressor.reset(for: .pkzip(.shrink, decodedSize: -1)) }
    }

    @Test func zipMethods() {
        #expect(DecompressionFormat(zipMethod: 1, uncompressedSize: nil) == .pkzip(.shrink))
        for level in 1...4 { #expect(DecompressionFormat(zipMethod: UInt16(level + 1), uncompressedSize: 5) == .pkzip(.reduce(level: level), decodedSize: 5)) }
        #expect(DecompressionFormat(zipMethod: 6, uncompressedSize: 5, flags: 0xFFF9) == .pkzip(.implode(has8KWindow: false, hasLiteralTree: false), decodedSize: 5))
        #expect(DecompressionFormat(zipMethod: 6, uncompressedSize: 5, flags: 2) == .pkzip(.implode(has8KWindow: true, hasLiteralTree: false), decodedSize: 5))
        #expect(DecompressionFormat(zipMethod: 6, uncompressedSize: 5, flags: 4) == .pkzip(.implode(has8KWindow: false, hasLiteralTree: true), decodedSize: 5))
    }

    // MARK: hwzip's

    static let samples = TestData.directory(set: "zip-legacy")
    static let hasSamples = FileManager.default.fileExists(atPath: samples.appending(path: "manifest.tsv").path(percentEncoded: false))

    static func checkSamples(where isWanted: (String) -> Bool, sweeps: Bool) throws {
        var decoder = PKZIPDecoder()
        let names = try FileManager.default.contentsOfDirectory(atPath: samples.path(percentEncoded: false)).filter { $0.hasSuffix(".zip") && isWanted($0) }.sorted()
        #expect(!names.isEmpty)
        for name in names {
            for file in try PKZIPTestFile.files([UInt8](Data(contentsOf: samples.appending(path: name)))) {
                guard let coding = file.coding else { continue }
                let decoded = try stream(file.packed, coding, size: file.size, with: &decoder)
                #expect(decoded.count == file.size && CRC32.checksum(decoded.span.bytes) == file.crc, "\(name)")
                if sweeps { try check(file.packed, coding, is: decoded, name, with: &decoder) }
            }
        }
    }

    @Test(.enabled(if: hasSamples, "no zip-legacy: Tools/test-data fetch zip-legacy"), .timeLimit(.minutes(1)))
    func hwzipSmall() throws { try Self.checkSamples(where: { !$0.contains("large") && !$0.contains("medium") }, sweeps: true) }
}

@Suite(.bulk) struct PKZIPBulkTests {
    @Test(.enabled(if: PKZIPDecoderTests.hasSamples, "no zip-legacy: Tools/test-data fetch zip-legacy"))
    func hwzip() throws { try PKZIPDecoderTests.checkSamples(where: { _ in true }, sweeps: false) }
}
