import Bytes
public import LHATestArchives

/// Writes Compact Pro's streams: its runs, and its LZ77 with Huffman codes, with any code lengths and symbols. For tests only.
public enum CompactProTestEncoder {
    public typealias Symbol = LHATestEncoder.Symbol

    /// How a code's lengths are chosen.
    public enum Shape: Sendable, CaseIterable {
        /// All alike, as short as they can be: an incomplete code, unless the symbols used are a power of 2.
        case flat
        /// 1, 2, 3, … bits, the rest 15 (or as long as they must be): long codes.
        case skewed
    }

    /// `data` with runs of 4 bytes and more written as such, 254 more at a time at most, and its 81 82s escaped.
    public static func runs(_ data: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = []
        var at = 0
        while at < data.count {
            let isEscape = data[at] == 0x81 && at + 1 < data.count && data[at + 1] == 0x82
            bytes += isEscape ? [0x81, 0x82, 0] : [data[at]]
            at += isEscape ? 2 : 1
            var repeats = 0
            while at + repeats < data.count, data[at + repeats] == data[at - 1] { repeats += 1 }
            guard repeats > 2 else { continue }
            at += repeats
            while repeats > 0 {
                let count = min(repeats, 254)
                bytes += [0x81, 0x82, UInt8(count + 1)]
                repeats -= count
            }
        }
        return bytes
    }

    /// The whole coding of `data`: its runs, then those as literals and greedy matches.
    public static func lzh(_ data: [UInt8], shape: Shape = .flat) -> [UInt8] {
        lzh(LHATestEncoder.symbols(for: runs(data), window: 8191, longest: 63), shape: shape)
    }

    /// `symbols` in blocks, each ended by the symbol that brings its weight to 0x1FFF0. A match's length is 0 through 63 and its
    /// distance 0 through 8,191, as written.
    public static func lzh(_ symbols: [Symbol], shape: Shape = .flat) -> [UInt8] {
        blocks(symbols, shape: shape).bytes
    }

    /// ``lzh(_:shape:)-([Symbol],_)``, and how many bytes the symbols of each block but the last take.
    public static func blocks(_ symbols: [Symbol], shape: Shape = .flat) -> (bytes: [UInt8], sizes: [Int]) {
        var bytes: [UInt8] = []
        var sizes: [Int] = []
        var at = 0
        while at < symbols.count {
            var end = at, weight = 0
            while end < symbols.count, weight < 0x1FFF0 {
                if case .literal = symbols[end] { weight += 2 } else { weight += 3 }
                end += 1
            }
            if at > 0 { bytes += [0, 0] }
            let size = block(symbols[at..<end], shape: shape, to: &bytes, pads: end < symbols.count)
            if end < symbols.count { sizes.append(size) }
            at = end
        }
        return (bytes, sizes)
    }

    private static func block(_ symbols: ArraySlice<Symbol>, shape: Shape, to bytes: inout [UInt8], pads: Bool) -> Int {
        var used = [Set<Int>(), Set<Int>(), Set<Int>()]
        for symbol in symbols {
            switch symbol {
            case let .literal(byte): used[0].insert(Int(byte))
            case let .match(length, distance):
                used[1].insert(length)
                used[2].insert(distance >> 6)
            }
        }
        var codes: [[(code: Int, length: Int)]] = []
        for (symbols, count) in zip(used, [256, 64, 128]) {
            var lengths = lengths(symbols, count: count, shape: shape)
            codes.append(self.codes(lengths))
            // The lengths' bytes up to the last that isn't 0.
            while lengths.count >= 2, lengths.suffix(2) == [0, 0] { lengths.removeLast(2) }
            bytes.append(UInt8(lengths.count / 2))
            for index in stride(from: 0, to: lengths.count, by: 2) {
                bytes.append(UInt8(lengths[index] << 4 | lengths[index + 1]))
            }
        }
        var writer = LHATestEncoder(offsetCountBits: 0)
        for symbol in symbols {
            switch symbol {
            case let .literal(byte):
                writer.write(1, 1)
                writer.write(codes[0][Int(byte)].code, codes[0][Int(byte)].length)
            case let .match(length, distance):
                writer.write(0, 1)
                writer.write(codes[1][length].code, codes[1][length].length)
                writer.write(codes[2][distance >> 6].code, codes[2][distance >> 6].length)
                writer.write(distance & 63, 6)
            }
        }
        let data = writer.finished()
        // To a word's end; the next block's is two bytes on.
        bytes += data + (pads && data.count % 2 == 1 ? [0] : [])
        return data.count
    }

    private static func lengths(_ used: Set<Int>, count: Int, shape: Shape) -> [Int] {
        var lengths = [Int](repeating: 0, count: count)
        var left = used.sorted()
        var next = 1
        if shape == .skewed {
            // As long as those left fit in 15-bit codes after this one.
            while left.count > 1, left.count - 1 <= 1 << (15 - next) {
                lengths[left.removeFirst()] = next
                next += 1
            }
        }
        var width = 0
        while 1 << width < left.count { width += 1 }
        for symbol in left {
            lengths[symbol] = shape == .skewed && left.count > 1 ? 15 : max(next - 1 + width, 1)
        }
        return lengths
    }

    /// Canonical codes, by length and then by symbol.
    private static func codes(_ lengths: [Int]) -> [(code: Int, length: Int)] {
        var codes = lengths.map { (code: 0, length: $0) }
        var code = 0
        for length in 1...15 {
            for symbol in lengths.indices where lengths[symbol] == length {
                codes[symbol].code = code >> (15 - length)
                code += 1 << (15 - length)
            }
        }
        return codes
    }
}
