import Bytes

/// Writes LHA's static Huffman streams (`-lh4-` to `-lhx-`, LHARK's), for what no LHA program writes: any code lengths,
/// block sizes, and distances. For tests only: its matches are greedy and its codes are plain.
public struct LHATestEncoder {
    public enum Symbol: Sendable, Hashable {
        case literal(UInt8)
        case match(length: Int, distance: Int)
    }

    /// How a code's lengths are chosen.
    public enum Shape: Sendable, CaseIterable {
        /// All alike, as short as they can be.
        case flat
        /// 1, 2, 3, … bits, the rest 16 (or as long as they must be): long codes.
        case skewed
    }

    /// The offset code's count's bits, and LHARK's slots.
    let offsetCountBits: Int
    let isLHARK: Bool
    let symbolCount: Int
    public private(set) var bytes: [UInt8] = []
    private var pending: UInt64 = 0
    private var pendingCount = 0

    public init(offsetCountBits: Int, isLHARK: Bool = false) {
        self.offsetCountBits = offsetCountBits
        self.isLHARK = isLHARK
        symbolCount = isLHARK ? 289 : 510
    }

    public mutating func write(_ value: Int, _ count: Int) {
        for bit in stride(from: count - 1, through: 0, by: -1) {
            pending = pending << 1 | UInt64(value >> bit & 1)
            pendingCount += 1
            if pendingCount == 8 {
                bytes.append(UInt8(pending))
                pending = 0
                pendingCount = 0
            }
        }
    }

    /// The stream, its last byte padded.
    public consuming func finished() -> [UInt8] {
        while pendingCount > 0 { write(0, 1) }
        return bytes
    }

    // MARK: Slots

    static func bitWidth(_ value: Int) -> Int { Int.bitWidth - value.leadingZeroBitCount }

    /// A match length's main symbol and extra bits.
    func lengthSlot(_ length: Int) -> (symbol: Int, extra: Int, bits: Int) {
        guard isLHARK, length >= 11 else { return (length + 253, 0, 0) }
        guard length < 514 else { return (288, 0, 0) }
        let value = length - 3, bits = Self.bitWidth(value) - 3
        return (260 + 4 * bits + (value >> bits & 3), value & (1 << bits - 1), bits)
    }

    /// A distance's slot and extra bits.
    func offsetSlot(_ distance: Int) -> (symbol: Int, extra: Int, bits: Int) {
        let value = distance - 1
        guard isLHARK else {
            let width = Self.bitWidth(value)
            return width < 2 ? (width, 0, 0) : (width, value & (1 << (width - 1) - 1), width - 1)
        }
        guard value >= 4 else { return (value, 0, 0) }
        let bits = Self.bitWidth(value) - 2
        return (2 * bits + 2 + (value >> bits & 1), value & (1 << bits - 1), bits)
    }

    // MARK: Codes

    /// Lengths for the symbols used (counts above 0), most used first.
    static func lengths(_ counts: [Int], shape: Shape) -> [UInt8] {
        let used = counts.indices.filter { counts[$0] > 0 }.sorted { (counts[$0], $1) > (counts[$1], $0) }
        var lengths = [UInt8](repeating: 0, count: counts.count)
        var next = 0
        if shape == .skewed {
            // As long as what's left fits in 16-bit codes after this one.
            while next < used.count - 1, used.count - next - 1 <= 1 << (15 - next) {
                lengths[used[next]] = UInt8(next + 1)
                next += 1
            }
        }
        let left = used.count - next
        for symbol in used[next...] {
            lengths[symbol] = shape == .skewed && left > 1 ? 16 : UInt8(next + max(next == 0 ? 1 : 0, bitWidth(left - 1)))
        }
        return lengths
    }

    static func codes(_ lengths: [UInt8]) -> [Int] {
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

    /// Lengths as the level and offset codes write them; after the third, `skips` says how many are left out.
    mutating func writePlain(_ lengths: [UInt8], countBits: Int, skips: Bool) {
        let count = (lengths.lastIndex { $0 > 0 } ?? -1) + 1
        write(count, countBits)
        var index = 0
        while index < count {
            let length = Int(lengths[index])
            if length < 7 { write(length, 3) } else {
                write(7, 3)
                for _ in 7..<length { write(1, 1) }
                write(0, 1)
            }
            index += 1
            if skips, index == 3 {
                var skipped = 0
                while skipped < 3, index < count, lengths[index] == 0 {
                    skipped += 1
                    index += 1
                }
                write(skipped, 2)
            }
        }
    }

    // MARK: Blocks

    /// Writes one block. A code of one symbol is written as one, which takes no bits, unless `writesSingles` is `false`
    /// (then with a 1-bit code). A count of 65,536 is written as 0.
    public mutating func block(_ symbols: [Symbol], shape: Shape = .flat, writesSingles: Bool = true) {
        precondition(!symbols.isEmpty && symbols.count <= 1 << 16)
        var mainCounts = [Int](repeating: 0, count: symbolCount), offsetCounts = [Int](repeating: 0, count: 63)
        for symbol in symbols {
            switch symbol {
            case let .literal(byte): mainCounts[Int(byte)] += 1
            case let .match(length, distance):
                mainCounts[lengthSlot(length).symbol] += 1
                offsetCounts[offsetSlot(distance).symbol] += 1
            }
        }
        write(symbols.count & 0xFFFF, 16)
        let mainUsed = mainCounts.indices.filter { mainCounts[$0] > 0 }, offsetUsed = offsetCounts.indices.filter { offsetCounts[$0] > 0 }
        var main = Self.lengths(mainCounts, shape: shape), offsets = Self.lengths(offsetCounts, shape: shape)

        if mainUsed.count == 1, writesSingles {
            // No lengths: a level code of one symbol (any), then the main code's.
            write(0, 5)
            write(0, 5)
            write(0, 9)
            write(mainUsed[0], 9)
            main = [UInt8](repeating: 0, count: symbolCount)
        } else {
            // Runs of unused symbols, and lengths.
            let count = (main.lastIndex { $0 > 0 } ?? -1) + 1
            var items: [(symbol: Int, extra: Int, bits: Int)] = []
            var index = 0
            while index < count {
                if main[index] > 0 {
                    items.append((Int(main[index]) + 2, 0, 0))
                    index += 1
                    continue
                }
                var run = 1
                while index + run < count, main[index + run] == 0 { run += 1 }
                index += run
                while run > 0 {
                    if run >= 20 {
                        let taken = min(run, 531)
                        items.append((2, taken - 20, 9))
                        run -= taken
                    } else if run >= 3 {
                        let taken = min(run, 18)
                        items.append((1, taken - 3, 4))
                        run -= taken
                    } else {
                        items.append((0, 0, 0))
                        run -= 1
                    }
                }
            }
            var levelCounts = [Int](repeating: 0, count: 19)
            for item in items { levelCounts[item.symbol] += 1 }
            let levelUsed = levelCounts.indices.filter { levelCounts[$0] > 0 }
            var level = Self.lengths(levelCounts, shape: shape)
            if levelUsed.count == 1, writesSingles {
                write(0, 5)
                write(levelUsed[0], 5)
                level = [UInt8](repeating: 0, count: 19)
            } else {
                writePlain(level, countBits: 5, skips: true)
            }
            let levelCodes = Self.codes(level)
            write(count, 9)
            for item in items {
                write(levelCodes[item.symbol], Int(level[item.symbol]))
                write(item.extra, item.bits)
            }
        }
        if offsetUsed.isEmpty || offsetUsed.count == 1 && writesSingles {
            write(0, offsetCountBits)
            write(offsetUsed.first ?? 0, offsetCountBits)
            offsets = [UInt8](repeating: 0, count: 63)
        } else {
            writePlain(offsets, countBits: offsetCountBits, skips: false)
        }

        let mainCodes = Self.codes(main), offsetCodes = Self.codes(offsets)
        for symbol in symbols {
            switch symbol {
            case let .literal(byte): write(mainCodes[Int(byte)], Int(main[Int(byte)]))
            case let .match(length, distance):
                let one = lengthSlot(length), two = offsetSlot(distance)
                write(mainCodes[one.symbol], Int(main[one.symbol]))
                write(one.extra, one.bits)
                write(offsetCodes[two.symbol], Int(offsets[two.symbol]))
                write(two.extra, two.bits)
            }
        }
    }

    // MARK: Symbols

    /// What `symbols` decode to, from a window of `before` (spaces, LHA's).
    public static func expand(_ symbols: [Symbol], before: UInt8 = 0x20) -> [UInt8] {
        var output: [UInt8] = []
        for symbol in symbols {
            switch symbol {
            case let .literal(byte): output.append(byte)
            case let .match(length, distance):
                for _ in 0..<length { output.append(distance > output.count ? before : output[output.count - distance]) }
            }
        }
        return output
    }

    /// `data` as literals and greedy matches of 3 to `longest` bytes, within `window`.
    public static func symbols(for data: [UInt8], window: Int, longest: Int = 256) -> [Symbol] {
        var last: [UInt32: Int] = [:]
        var symbols: [Symbol] = []
        var at = 0
        while at < data.count {
            guard at + 3 <= data.count else {
                symbols.append(.literal(data[at]))
                at += 1
                continue
            }
            let key = UInt32(data[at]) | UInt32(data[at + 1]) << 8 | UInt32(data[at + 2]) << 16
            var length = 0
            if let from = last[key], at - from <= window {
                while length < longest, at + length < data.count, data[from + length] == data[at + length] { length += 1 }
                symbols.append(.match(length: length, distance: at - from))
            } else {
                symbols.append(.literal(data[at]))
                length = 1
            }
            last[key] = at
            at += length
        }
        return symbols
    }

    /// `symbols` in blocks of at most `blockSize`.
    public mutating func blocks(_ symbols: [Symbol], blockSize: Int, shape: Shape = .flat) {
        var at = 0
        while at < symbols.count {
            block(Array(symbols[at..<min(at + blockSize, symbols.count)]), shape: shape)
            at += blockSize
        }
    }
}
