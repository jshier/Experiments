import Bytes
import BytesCompression
import BytesTesting
import BytesTestSupport
import Testing

/// The fast command loop's unchecked refills (`BrotliStream.literalMargin`): streams no encoder makes, whose commands take
/// the most bits a command can (15-bit codes everywhere, a block switch with 24 extra bits before a literal, a command, or
/// a distance), cut at every byte, with the input's last byte the last before an unreadable page.
@Suite struct BrotliFastMarginTests {
    @Test(arguments: [false, true])
    func everyCutOfWorstCaseCommands(mapsLiterals: Bool) {
        Self.check(CraftedBrotli(seed: mapsLiterals ? 1 : 2, commandCount: 12, commandTypes: 1, mapsLiterals: mapsLiterals))
    }

    /// The same codes with random bits for commands (most are some symbol, so they go on for a while), as Google decodes them.
    @Test func randomCommandsMatchGoogle() {
        Self.checkRandomCommands(CraftedBrotli(seed: 3, commandCount: 12, commandTypes: 1, mapsLiterals: false), iterations: 200)
    }

    static func checkRandomCommands(_ stream: CraftedBrotli, iterations: Int) {
        var rng = SplitMix64(seed: stream.seed)
        let region = GuardedRegion()
        for iteration in 0..<iterations {
            let count = Int.random(in: 8...400, using: &rng)
            let bytes = Array(stream.compressed[..<stream.headerByteCount]) + (0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }
            let input = region.buffer(bytes.count, atEnd: true)
            input.copyBytes(from: bytes)
            #expect(
                decodeAll(RawSpan(_unsafeStart: UnsafeRawPointer(input.baseAddress!), byteCount: bytes.count)) == googleBrotliDecompress(bytes),
                "seed \(stream.seed), iteration \(iteration)"
            )
        }
    }

    /// `brotliDecodeAll` of bytes where they are.
    private static func decodeAll(_ bytes: RawSpan) -> Outcome {
        var decoder = BrotliDecoder()
        var output = [UInt8](repeating: 0, count: 1 << 16)
        let count: Int? = output.withUnsafeMutableBytes { raw in
            var span = OutputRawSpan(buffer: raw, initializedCount: 0)
            let consumed = try? decoder.decompressAll(bytes, into: &span)
            let count = span.finalize(for: raw)
            return consumed == bytes.byteCount ? count : nil
        }
        return count.map { .decoded(Array(output[..<$0])) } ?? .failed
    }

    /// Decodes `stream` whole, as Google's decoder must, and every cut of it past its header, both as a truncated final
    /// input and as the first piece of a longer one.
    static func check(_ stream: CraftedBrotli) {
        #expect(googleBrotliDecompress(stream.compressed) == .decoded(stream.original), "seed \(stream.seed)")
        let region = GuardedRegion()
        guard stream.compressed.count <= region.page else {
            Issue.record("\(stream.compressed.count) bytes: more than a page")
            return
        }
        var decoder = BrotliDecoder()
        var output = [UInt8](repeating: 0, count: stream.original.count + 4096)
        for cut in stream.headerByteCount...stream.compressed.count {
            let input = region.buffer(cut, atEnd: true)
            input.copyBytes(from: stream.compressed[..<cut])
            let bytes = RawSpan(_unsafeStart: UnsafeRawPointer(input.baseAddress!), byteCount: cut)
            for isFinal in [true, false] {
                var failure: BytesError?
                let count = output.withUnsafeMutableBytes { raw in
                    var span = OutputRawSpan(buffer: raw, initializedCount: 0)
                    do throws(BytesError) {
                        if isFinal {
                            _ = try decoder.decompressAll(bytes, into: &span)
                        } else {
                            decoder.reset()
                            _ = try decoder.decompress(bytes, into: &span)
                        }
                    } catch {
                        failure = error
                    }
                    return span.finalize(for: raw)
                }
                #expect(failure == (isFinal && cut < stream.compressed.count ? .insufficientData : nil), "seed \(stream.seed), cut \(cut)")
                #expect(output[..<count].elementsEqual(stream.original.prefix(count)), "seed \(stream.seed), cut \(cut)")
                #expect(cut < stream.compressed.count || count == stream.original.count, "seed \(stream.seed)")
            }
        }
    }
}

@Suite(.bulk) struct BrotliFastMarginBulkTests {
    @Test(arguments: 10..<34 as Range<UInt64>)
    func everyCutOfWorstCaseCommands(seed: UInt64) {
        BrotliFastMarginTests.check(CraftedBrotli(
            seed: seed, commandCount: 40, commandTypes: seed % 4 < 2 ? 14 : 1, mapsLiterals: seed % 2 == 0
        ))
    }

    @Test(arguments: 40..<48 as Range<UInt64>)
    func randomCommandsMatchGoogle(seed: UInt64) {
        BrotliFastMarginTests.checkRandomCommands(
            CraftedBrotli(seed: seed, commandCount: 12, commandTypes: seed % 4 < 2 ? 14 : 1, mapsLiterals: seed % 2 == 0), iterations: 5_000
        )
    }
}

/// A Brotli stream of one meta-block, written symbol by symbol (RFC 7932): every prefix code has 16 symbols, of lengths 1 to
/// 15 and 15 again, and most symbols written are the 15-bit ones.
struct CraftedBrotli {
    let seed: UInt64
    private(set) var compressed: [UInt8] = []
    private(set) var original: [UInt8] = []
    /// The bytes before the first command.
    private(set) var headerByteCount = 0

    /// Bits, the least significant first.
    private struct Bits {
        var bits: [Bool] = []

        mutating func write(_ value: Int, _ count: Int) {
            for bit in 0..<count {
                bits.append(value >> bit & 1 != 0)
            }
        }

        var bytes: [UInt8] {
            stride(from: 0, to: bits.count, by: 8).map { start in
                bits[start..<min(start + 8, bits.count)].enumerated().reduce(0) { $0 | ($1.element ? 1 << UInt8($1.offset) : 0) }
            }
        }
    }

    /// A canonical prefix code.
    private struct Code {
        /// Each used symbol's length and its code, reversed to be written least significant bit first.
        var entries: [Int: (length: Int, code: Int)] = [:]
        let longest: [Int]

        /// `lengths` for each symbol, 0 for unused ones.
        init(lengths: [Int]) {
            var code = 0
            for length in 1...15 {
                for symbol in lengths.indices where lengths[symbol] == length {
                    let reversed = (0..<length).reduce(0) { $0 | (code >> $1 & 1) << (length - 1 - $1) }
                    entries[symbol] = (length, reversed)
                    code += 1
                }
                code <<= 1
            }
            let most = lengths.max()!
            longest = lengths.indices.filter { lengths[$0] == most }
        }

        /// 16 symbols of `candidates` with lengths 1 to 15 and 15, the last for `longest`; written to `bits`.
        init(_ candidates: [Int], longest: (Int, Int), using rng: inout SplitMix64, to bits: inout Bits) {
            var others = candidates.filter { $0 != longest.0 && $0 != longest.1 }
            others.shuffle(using: &rng)
            var lengths = [Int](repeating: 0, count: candidates.max()! + 1)
            for (index, symbol) in others.prefix(14).enumerated() {
                lengths[symbol] = index + 1
            }
            lengths[longest.0] = 15
            lengths[longest.1] = 15
            self.init(lengths: lengths)
            // A complex code (HSKIP 0): the code lengths' code has all 18 symbols, 14 of 4 bits and 4 of 5.
            bits.write(0, 2)
            let order = [1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15]
            let lengthLengths = (0..<18).map { $0 < 14 ? 4 : 5 }
            for symbol in order {
                // The fixed code of the lengths 4 (01) and 5 (1111).
                if lengthLengths[symbol] == 4 { bits.write(1, 2) } else { bits.write(15, 4) }
            }
            let code = Code(lengths: lengthLengths)
            var symbol = 0
            // The last used symbol fills the code, and reading stops there.
            while symbol <= lengths.lastIndex(where: { $0 != 0 })! {
                if lengths[symbol..<min(symbol + 11, lengths.count)].allSatisfy({ $0 == 0 }) {
                    // Ten zeros, and one by itself: a second run code right after would multiply the first.
                    code.write(17, to: &bits)
                    bits.write(7, 3)
                    code.write(0, to: &bits)
                    symbol += 11
                } else {
                    code.write(lengths[symbol], to: &bits)
                    symbol += 1
                }
            }
        }

        func write(_ symbol: Int, to bits: inout Bits) {
            bits.write(entries[symbol]!.code, entries[symbol]!.length)
        }

        /// Usually one of the longest codes, which `isAllowed` allows.
        func pick(using rng: inout SplitMix64, where isAllowed: (Int) -> Bool = { _ in true }) -> Int {
            let allowed = longest.filter(isAllowed)
            if !allowed.isEmpty, Int.random(in: 0..<8, using: &rng) != 0 { return allowed.randomElement(using: &rng)! }
            return entries.keys.sorted().filter(isAllowed).randomElement(using: &rng)!
        }
    }

    /// A category's blocks: with several types, their codes and where the stream is in them.
    private struct Blocks {
        static let bases = [1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, 8433, 16625]
        static let extraBits = [2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24]
        let typeCount: Int
        var codes: (types: Code, counts: Code)?
        var type = 0
        var previous = 1
        var left = 1 << 24

        init(typeCount: Int, using rng: inout SplitMix64, to bits: inout Bits) {
            self.typeCount = typeCount
            guard typeCount > 1 else {
                bits.write(0, 1)
                return
            }
            // 9 to 16 types: 3 extra bits.
            bits.write(1, 1)
            bits.write(3, 3)
            bits.write(typeCount - 9, 3)
            let types = Code(Array(0..<(typeCount + 2)), longest: (0, typeCount), using: &rng, to: &bits)
            let counts = Code(Array(0..<16) + [25], longest: (0, 25), using: &rng, to: &bits)
            codes = (types, counts)
            writeCount(using: &rng, to: &bits, canBeLongest: false)
        }

        mutating func writeCount(using rng: inout SplitMix64, to bits: inout Bits, canBeLongest: Bool) {
            // The longest block, with its 24 extra bits, is a category's last here: seldom, so there are others first.
            let isLongest = canBeLongest && Int.random(in: 0..<6, using: &rng) == 0
            let symbol = isLongest ? 25 : codes!.counts.pick(using: &rng) { $0 != 25 }
            let extra = isLongest ? Int.random(in: 0..<(1 << 24), using: &rng) : Int.random(in: 0..<4, using: &rng)
            codes!.counts.write(symbol, to: &bits)
            bits.write(extra, Self.extraBits[symbol])
            left = Self.bases[symbol] + extra
        }

        /// Before each symbol of the category.
        mutating func next(using rng: inout SplitMix64, to bits: inout Bits) {
            if left == 0 {
                let symbol = codes!.types.pick(using: &rng)
                codes!.types.write(symbol, to: &bits)
                let next = symbol == 0 ? previous : symbol == 1 ? (type + 1) % typeCount : symbol - 2
                (previous, type) = (type, next)
                writeCount(using: &rng, to: &bits, canBeLongest: true)
            }
            left -= 1
        }
    }

    init(seed: UInt64, commandCount: Int, commandTypes: Int, mapsLiterals: Bool) {
        self.seed = seed
        var rng = SplitMix64(seed: seed)
        var header = Bits()
        var literals = Blocks(typeCount: 14, using: &rng, to: &header)
        var commands = Blocks(typeCount: commandTypes, using: &rng, to: &header)
        var distances = Blocks(typeCount: 14, using: &rng, to: &header)
        header.write(0, 2 + 4) // No postfix bits or direct distances.
        header.write(0, 2 * 14) // Contexts: the last byte's low 6 bits.
        var map = [Int](repeating: 0, count: 64 * 14)
        if mapsLiterals {
            // Two trees, no run codes, a simple code of two symbols, the map, no move-to-front.
            header.write(1, 1 + 3)
            header.write(0, 1)
            header.write(1, 2)
            header.write(1, 2)
            header.write(0b10, 2)
            for index in map.indices {
                map[index] = Int.random(in: 0...1, using: &rng)
                header.write(map[index], 1)
            }
            header.write(0, 1)
        } else {
            header.write(0, 1)
        }
        header.write(0, 1) // One distance tree.
        let literalCodes = (0..<(mapsLiterals ? 2 : 1)).map { _ in Code(Array(0..<40), longest: (3, 39), using: &rng, to: &header) }
        // Explicit distances: inserts of 0 to 5 bytes, or 10 to 25 (2 and 3 extra bits); copies of 2 to 9.
        let commandCodes = (0..<commandTypes).map { _ in
            Code(Array(128..<176) + Array(256..<280), longest: (168, 279), using: &rng, to: &header)
        }
        let distanceCode = Code(Array(0..<16), longest: (0, 1), using: &rng, to: &header)

        var body = Bits()
        var last = [4, 11, 15, 16] // The latest first.
        for index in 0..<commandCount {
            commands.next(using: &rng, to: &body)
            // The first command inserts enough for every distance after it.
            let code = commandCodes[commands.type]
            let symbol = index == 0 ? 279 : code.pick(using: &rng)
            code.write(symbol, to: &body)
            var insert = symbol >> 3 & 7
            if symbol >= 256 {
                let extraBits = [2, 2, 3][insert]
                let extra = Int.random(in: 0..<(1 << extraBits), using: &rng)
                insert = [10, 14, 18][insert] + extra
                body.write(extra, extraBits)
            }
            for _ in 0..<insert {
                literals.next(using: &rng, to: &body)
                let code = literalCodes[map[literals.type << 6 | Int(original.last ?? 0) & 0x3F]]
                let literal = code.pick(using: &rng)
                code.write(literal, to: &body)
                original.append(UInt8(literal))
            }
            func distance(_ code: Int) -> Int {
                code < 4 ? last[code] : last[code < 10 ? 0 : 1] + [-1, 1, -2, 2, -3, 3][(code - 4) % 6]
            }
            distances.next(using: &rng, to: &body)
            let short = distanceCode.pick(using: &rng) { distance($0) > 0 && distance($0) <= original.count }
            distanceCode.write(short, to: &body)
            let value = distance(short)
            if short != 0 { last = [value] + last.prefix(3) }
            for _ in 0..<(2 + symbol & 7) {
                original.append(original[original.count - value])
            }
        }

        // A 64 KB window; the last meta-block, not empty, its size in 4 nibbles.
        var stream = Bits()
        stream.write(0, 1)
        stream.write(0b01, 2)
        stream.write(0, 2)
        stream.write(original.count - 1, 16)
        stream.bits += header.bits
        headerByteCount = (stream.bits.count + 7) / 8
        stream.bits += body.bits
        compressed = stream.bytes
    }
}
