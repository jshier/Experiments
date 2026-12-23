/// Bits written most significant first into 16-bit little-endian words, as LZX's bitstream has them.
struct LZXBits {
    var bytes: [UInt8] = []
    var word = 0
    var count = 0

    mutating func write(_ value: Int, _ bits: Int) {
        for bit in stride(from: bits - 1, through: 0, by: -1) {
            word = word << 1 | (value >> bit & 1)
            count += 1
            if count == 16 {
                bytes.append(UInt8(word & 0xFF))
                bytes.append(UInt8(word >> 8))
                word = 0
                count = 0
            }
        }
    }

    /// Zeros to the next word (none at one).
    mutating func align() {
        if count > 0 { write(0, 16 - count) }
    }
}

/// Canonical Huffman codes for the test encoders: their own, so an error in the package's builder can't hide one in its
/// decoder.
package enum TestHuffman {
    /// Code lengths of at most `limit` for `frequencies` (0: no code). One used symbol gets a second one's company, as
    /// LZX needs at least two.
    package static func lengths(_ frequencies: [Int], limit: Int) -> [Int] {
        var frequencies = frequencies
        let used = frequencies.indices.filter { frequencies[$0] > 0 }
        if used.isEmpty { return frequencies.map { _ in 0 } }
        if used.count == 1 { frequencies[used[0] == 0 ? 1 : 0] = 1 }
        // The tree, by repeated merging of the two lightest (alphabets are small).
        var nodes = frequencies.indices.filter { frequencies[$0] > 0 }.map { (weight: frequencies[$0], symbols: [$0]) }
        var lengths = [Int](repeating: 0, count: frequencies.count)
        nodes.sort { $0.weight > $1.weight }
        while nodes.count > 1 {
            let one = nodes.removeLast(), other = nodes.removeLast()
            let merged = (weight: one.weight + other.weight, symbols: one.symbols + other.symbols)
            for symbol in merged.symbols {
                lengths[symbol] += 1
            }
            let place = nodes.firstIndex { $0.weight < merged.weight } ?? nodes.count
            nodes.insert(merged, at: place)
        }
        // Too long: cut to the limit, then lengthen the longest shorter codes until the code fits again.
        guard lengths.contains(where: { $0 > limit }) else { return lengths }
        for symbol in lengths.indices where lengths[symbol] > limit {
            lengths[symbol] = limit
        }
        let full = 1 << limit
        var sum = lengths.reduce(0) { $1 > 0 ? $0 + full >> $1 : $0 }
        while sum > full {
            let symbol = lengths.indices.filter { lengths[$0] > 0 && lengths[$0] < limit }.max { lengths[$0] < lengths[$1] }!
            sum -= full >> (lengths[symbol] + 1)
            lengths[symbol] += 1
        }
        // And shorten codes of the limit's length into any space that left.
        for symbol in lengths.indices.reversed() where lengths[symbol] == limit && sum < full {
            sum += 1
            lengths[symbol] -= 1
        }
        return lengths
    }

    /// Each symbol's code (canonical, most significant bit first).
    package static func codes(_ lengths: [Int]) -> [Int] {
        var codes = [Int](repeating: 0, count: lengths.count)
        var code = 0
        for length in 1...16 {
            for symbol in lengths.indices where lengths[symbol] == length {
                codes[symbol] = code
                code += 1
            }
            code <<= 1
        }
        return codes
    }
}
