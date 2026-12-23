import Bytes
public import BytesCompression
import CabinetTestArchives
public import LHATestArchives

/// Writes PKZIP 1's streams (Shrink, Reduce, Implode), for what no archive at hand has: any matches, code lengths, and
/// codes. For tests only: its matches are greedy.
public enum PKZIPTestEncoder {
    public typealias Symbol = LHATestEncoder.Symbol

    /// `data` compressed as `coding` says.
    ///
    /// - Parameters:
    ///   - reachesBack: Whether matches may start before the stream, among its zeros.
    public static func encode(
        _ data: [UInt8], as coding: PKZIPCoding, reachesBack: Bool = false, shape: LHATestEncoder.Shape = .flat
    ) -> [UInt8] {
        switch coding {
        case .shrink: return shrink(data)
        case let .reduce(level):
            // PKZIP's Reduce writes no match that overlaps itself, but the format has them.
            let found = symbols(data, window: 256 << level, longest: 255 + 3 + (1 << (8 - level)) - 1, reachesBack: reachesBack)
            var at = 0
            return reduce(found.flatMap { symbol -> [Symbol] in
                defer { if case let .match(length, _) = symbol { at += length } else { at += 1 } }
                // 3 bytes from the last 256 can't be written: V would be 0, a literal.
                if case .match(3, ...256) = symbol { return data[at..<(at + 3)].map { .literal($0) } }
                return [symbol]
            }, level: level)
        case let .implode(has8KWindow, hasLiteralTree, hasPKZIP101Lengths):
            let minimum = (hasPKZIP101Lengths ? has8KWindow : hasLiteralTree) ? 3 : 2
            let found = symbols(data, window: has8KWindow ? 8192 : 4096, longest: minimum + 63 + 255, reachesBack: reachesBack)
            return implode(found, has8KWindow: has8KWindow, hasLiteralTree: hasLiteralTree, minimum: minimum, shape: shape)
        }
    }

    /// `data`'s literals and matches, some of them (`reachesBack`) from the zeros before it.
    static func symbols(_ data: [UInt8], window: Int, longest: Int, reachesBack: Bool) -> [Symbol] {
        guard reachesBack else { return LHATestEncoder.symbols(for: data, window: window, longest: longest) }
        let zeros = data.prefix { $0 == 0 }.count
        guard zeros >= 3 else { return LHATestEncoder.symbols(for: data, window: window, longest: longest) }
        let length = min(zeros, longest)
        return [.match(length: length, distance: window)] + LHATestEncoder.symbols(for: Array(data[length...]), window: window, longest: longest)
    }

    // MARK: Shrink

    /// Shrink's stream, its table cleared in part when it's full, as PKZIP does.
    static func shrink(_ data: [UInt8]) -> [UInt8] {
        guard let first = data.first else { return [] }
        var bits = LSBBits()
        var width = 9
        var strings: [Int: Int] = [:] // Prefix and byte to code.
        var prefixes = [Int](repeating: -1, count: 8192)
        var bytes = [Int](repeating: 0, count: 8192)
        var free = Array(257..<8192), taken = 0
        func write(_ code: Int) {
            while code >= 1 << width {
                bits.write(256, width)
                bits.write(1, width)
                width += 1
            }
            bits.write(code, width)
        }
        var code = Int(first)
        for byte in data.dropFirst() {
            if let longer = strings[code << 8 | Int(byte)] {
                code = longer
                continue
            }
            write(code)
            if taken == free.count {
                bits.write(256, width)
                bits.write(2, width)
                let used = Set(prefixes[257...])
                free = (257..<8192).filter { !used.contains($0) }
                taken = 0
                for gone in free where prefixes[gone] >= 0 {
                    strings[prefixes[gone] << 8 | bytes[gone]] = nil
                    prefixes[gone] = -1
                }
            }
            if taken < free.count {
                let new = free[taken]
                taken += 1
                prefixes[new] = code
                bytes[new] = Int(byte)
                strings[code << 8 | Int(byte)] = new
            }
            code = Int(byte)
        }
        write(code)
        return bits.finished()
    }

    /// `codes` as they are, widened when one needs it.
    public static func shrinkCodes(_ codes: [Int]) -> [UInt8] {
        var bits = LSBBits(), width = 9
        for code in codes {
            while code >= 1 << width {
                bits.write(256, width)
                bits.write(1, width)
                width += 1
            }
            bits.write(code, width)
        }
        return bits.finished()
    }

    /// `codes` as they are, all `width` bits wide.
    public static func codes(_ codes: [Int], width: Int = 9) -> [UInt8] {
        var bits = LSBBits()
        for code in codes { bits.write(code, width) }
        return bits.finished()
    }

    // MARK: Reduce

    /// Reduce's stream of `symbols`.
    ///
    /// - Parameter setSize: The followers each byte has at most; by default as many as pay.
    public static func reduce(_ symbols: [Symbol], level: Int, setSize: Int? = nil) -> [UInt8] {
        let lengthBits = 8 - level, longFirst = 1 << lengthBits - 1
        var bytes: [Int] = []
        for symbol in symbols {
            switch symbol {
            case .literal(144): bytes += [144, 0]
            case let .literal(byte): bytes.append(Int(byte))
            case let .match(length, distance):
                let length = length - 3, distance = distance - 1
                precondition(length > 0 || distance > 0xFF, "A match that reads as a literal")
                bytes += [144, (distance >> 8) << lengthBits | min(length, longFirst)]
                if length >= longFirst { bytes.append(length - longFirst) }
                bytes.append(distance & 0xFF)
            }
        }
        // What follows each byte, most often first.
        var counts = [[Int: Int]](repeating: [:], count: 256)
        for (before, byte) in zip([0] + bytes, bytes) { counts[before][byte, default: 0] += 1 }
        let sets = counts.map { count -> [Int] in
            let ordered = count.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
            if let setSize { return Array(ordered.prefix(setSize)) }
            // Each size's cost: its bytes, its places, and the others in full.
            let total = count.values.reduce(0, +)
            return [0, 1, 2, 3, 4, 7, 8, 13, 16, 27, 32].filter { $0 <= ordered.count }.map { size -> (cost: Int, set: [Int]) in
                let set = Array(ordered.prefix(size))
                let held = set.reduce(0) { $0 + count[$1]! }
                return (size == 0 ? 8 * total : 8 * size + held * (1 + placeBits(size)) + (total - held) * 9, set)
            }.min { $0.cost < $1.cost }!.set
        }
        var bits = LSBBits()
        for set in sets.reversed() {
            bits.write(set.count, 6)
            for byte in set { bits.write(byte, 8) }
        }
        for (before, byte) in zip([0] + bytes, bytes) {
            let set = sets[before]
            if set.isEmpty {
                bits.write(byte, 8)
            } else if let place = set.firstIndex(of: byte) {
                bits.write(0, 1)
                bits.write(place, placeBits(set.count))
            } else {
                bits.write(1, 1)
                bits.write(byte, 8)
            }
        }
        return bits.finished()
    }

    static func placeBits(_ count: Int) -> Int { count <= 2 ? 1 : count <= 4 ? 2 : count <= 8 ? 3 : count <= 16 ? 4 : 5 }

    // MARK: Implode

    /// Implode's stream of `symbols`, whose shortest match is written as `minimum` bytes.
    public static func implode(
        _ symbols: [Symbol], has8KWindow: Bool, hasLiteralTree: Bool, minimum: Int, shape: LHATestEncoder.Shape = .flat
    ) -> [UInt8] {
        let lowBits = has8KWindow ? 7 : 6
        // Every symbol has a code.
        var literals = [Int](repeating: 1, count: 256), lengths = [Int](repeating: 1, count: 64), distances = lengths
        for symbol in symbols {
            switch symbol {
            case let .literal(byte): literals[Int(byte)] += 1
            case let .match(length, distance):
                lengths[min(length - minimum, 63)] += 1
                distances[(distance - 1) >> lowBits] += 1
            }
        }
        if shape == .skewed {
            // The rarest symbols' codes the shortest: 1, 2, 3, … bits, to 16.
            for symbol in 0..<256 { literals[symbol] = symbol < 40 ? 1 << symbol : 1 }
            for symbol in 0..<64 { (lengths[symbol], distances[symbol]) = (symbol < 40 ? 1 << symbol : 1, symbol > 23 ? 1 << (symbol - 24) : 1) }
        }
        var bits = LSBBits()
        let literalCode = Code(literals), lengthCode = Code(lengths), distanceCode = Code(distances)
        if hasLiteralTree { literalCode.writeLengths(&bits) }
        lengthCode.writeLengths(&bits)
        distanceCode.writeLengths(&bits)
        for symbol in symbols {
            switch symbol {
            case let .literal(byte):
                bits.write(1, 1)
                if hasLiteralTree { literalCode.write(Int(byte), &bits) } else { bits.write(Int(byte), 8) }
            case let .match(length, distance):
                bits.write(0, 1)
                bits.write((distance - 1) & (1 << lowBits - 1), lowBits)
                distanceCode.write((distance - 1) >> lowBits, &bits)
                let length = length - minimum
                lengthCode.write(min(length, 63), &bits)
                if length >= 63 { bits.write(length - 63, 8) }
            }
        }
        return bits.finished()
    }

    /// A code of Implode's: canonical, its bits inverted.
    struct Code {
        let lengths: [Int]
        let codes: [Int]

        init(_ frequencies: [Int]) {
            lengths = TestHuffman.lengths(frequencies, limit: 16)
            codes = TestHuffman.codes(lengths)
            precondition(lengths.reduce(0) { $0 + 1 << (16 - $1) } == 1 << 16, "A code that isn't full")
        }

        func writeLengths(_ bits: inout LSBBits) {
            var runs: [(length: Int, count: Int)] = []
            for length in lengths {
                if let last = runs.last, last.length == length, last.count < 16 { runs[runs.count - 1].count += 1 } else { runs.append((length, 1)) }
            }
            bits.write(runs.count - 1, 8)
            for run in runs { bits.write((run.count - 1) << 4 | (run.length - 1), 8) }
        }

        func write(_ symbol: Int, _ bits: inout LSBBits) {
            for bit in stride(from: lengths[symbol] - 1, through: 0, by: -1) { bits.write(~codes[symbol] >> bit & 1, 1) }
        }
    }
}

/// Bits written least significant first.
struct LSBBits {
    private var bytes: [UInt8] = []
    private var pending = 0
    private var count = 0

    mutating func write(_ value: Int, _ bits: Int) {
        pending |= value << count
        count += bits
        while count >= 8 {
            bytes.append(UInt8(pending & 0xFF))
            pending >>= 8
            count -= 8
        }
    }

    /// The bytes, the last one padded with zeros.
    func finished() -> [UInt8] { count > 0 ? bytes + [UInt8(pending & 0xFF)] : bytes }
}
