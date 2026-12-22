/// Writes Quantum streams for the decoder's tests, from Matthew Russotto's description of the format
/// (http://www.russotto.net/quantumcomp.html), checked against 7-Zip and cabextract as black boxes: every window from 1 KiB to
/// 2 MiB decodes to its input. His "in-place selection sort" is the one that exchanges a pair at every comparison, and a
/// frame is `(bits + 2)` bits rounded up to bytes (7-Zip refuses other sizes).
public enum QuantumTestStream {
    final class Model {
        var symbols: [Int]
        /// Cumulative frequencies, falling, with a 0 past the last.
        var totals: [Int]
        var untilSort = 4

        init(_ first: Int, _ count: Int) {
            symbols = (0..<count).map { first + $0 }
            totals = (0...count).map { count - $0 }
        }

        var count: Int { symbols.count }

        /// Counts the symbol before place `index`.
        func count(_ index: Int) {
            for place in 0..<index {
                totals[place] += 8
            }
            guard totals[0] > 3800 else { return }
            untilSort -= 1
            guard untilSort == 0 else {
                for place in (0..<count).reversed() {
                    totals[place] = max(totals[place] / 2, totals[place + 1] + 1)
                }
                return
            }
            var frequencies = (0..<count).map { (totals[$0] - totals[$0 + 1] + 1) / 2 }
            for one in 0..<(count - 1) {
                for other in (one + 1)..<count where frequencies[one] < frequencies[other] {
                    frequencies.swapAt(one, other)
                    symbols.swapAt(one, other)
                }
            }
            for place in (0..<count).reversed() {
                totals[place] = totals[place + 1] + frequencies[place]
            }
            untilSort = 50
        }
    }

    /// A frame's arithmetic coder. The decoder reads 16 bits ahead, so plain bits are put where it will be.
    struct Coder {
        var low = 0, high = 0xFFFF, follow = 0, shifts = 0
        var coded: [UInt8] = []
        var plain: [(at: Int, bits: [UInt8])] = []

        mutating func put(_ bit: UInt8) {
            coded.append(bit)
            coded += [UInt8](repeating: 1 - bit, count: follow)
            follow = 0
        }

        mutating func encode(_ symbol: Int, _ model: Model) {
            let index = model.symbols.firstIndex(of: symbol)! + 1, total = model.totals[0], range = high - low + 1
            high = low + model.totals[index - 1] * range / total - 1
            low += model.totals[index] * range / total
            while true {
                if low & 0x8000 == high & 0x8000 {
                    put(UInt8(low >> 15))
                } else if low & 0x4000 != 0, high & 0x4000 == 0 {
                    follow += 1
                    low &= 0x3FFF
                    high |= 0x4000
                } else {
                    break
                }
                low = low << 1 & 0xFFFF
                high = (high << 1 | 1) & 0xFFFF
                shifts += 1
            }
            model.count(index)
        }

        mutating func write(_ value: Int, _ bits: Int) {
            if bits > 0 { plain.append((16 + shifts, (0..<bits).map { UInt8(value >> (bits - 1 - $0) & 1) })) }
        }

        mutating func finish() -> [UInt8] {
            follow += 1
            put(low < 0x4000 ? 0 : 1)
            coded += [UInt8](repeating: 0, count: max(0, 16 + shifts - coded.count))
            var bits: [UInt8] = [], at = 0
            for (place, run) in plain {
                bits += coded[at..<place] + run
                at = place
            }
            bits += coded[at..<(16 + shifts)] + [0, 0]
            while bits.count % 8 != 0 {
                bits.append(0)
            }
            return stride(from: 0, to: bits.count, by: 8).map { start in bits[start..<(start + 8)].reduce(0) { $0 << 1 | $1 } }
        }
    }

    static let lengthExtra = [0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]

    /// `data` in frames of 32 KiB for a window of `windowBits` (10 through 21).
    public static func encode(_ data: [UInt8], windowBits: Int, frameSizes: [Int] = []) -> [LZXTestStream.Frame] {
        let ends = LZXTestStream.frameEnds(data.count, frameSizes)
        let slots = 2 * windowBits
        let slotExtra = (0..<42).map { $0 < 4 ? 0 : $0 / 2 - 1 }
        var slotBase = [0], lengthBase = [0]
        for slot in 1..<42 {
            slotBase.append(slotBase[slot - 1] + 1 << slotExtra[slot - 1])
        }
        for slot in 1..<27 {
            lengthBase.append(lengthBase[slot - 1] + 1 << lengthExtra[slot - 1])
        }
        let selector = Model(0, 7), literals = (0..<4).map { Model(64 * $0, 64) }
        let three = Model(0, min(slots, 24)), four = Model(0, min(slots, 36)), far = Model(0, slots), lengths = Model(0, 27)
        var last: [Int: Int] = [:]
        var frames: [LZXTestStream.Frame] = []
        var position = 0
        while position < data.count {
            let start = position, end = min(ends[frames.count], data.count)
            var coder = Coder()
            while position < end {
                var length = 0, slot = 0, distance = 0
                func key(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 | Int(data[at + 2]) << 16 }
                if position + 3 <= end, let previous = last[key(position)], position - previous <= 1 << windowBits {
                    distance = position - previous - 1
                    while length < 259, position + length < end, data[previous + length] == data[position + length] {
                        length += 1
                    }
                    slot = slotBase.lastIndex { $0 <= distance }!
                    if length == 3 && slot >= three.count || length == 4 && slot >= four.count { length = 0 }
                }
                switch length {
                case 3, 4:
                    coder.encode(length + 1, selector)
                    coder.encode(slot, length == 3 ? three : four)
                    coder.write(distance - slotBase[slot], slotExtra[slot])
                case 5...:
                    coder.encode(6, selector)
                    let lengthSlot = lengthBase.lastIndex { $0 <= length - 5 }!
                    coder.encode(lengthSlot, lengths)
                    coder.write(length - 5 - lengthBase[lengthSlot], lengthExtra[lengthSlot])
                    coder.encode(slot, far)
                    coder.write(distance - slotBase[slot], slotExtra[slot])
                default:
                    length = 1
                    coder.encode(Int(data[position]) >> 6, selector)
                    coder.encode(Int(data[position]), literals[Int(data[position]) >> 6])
                }
                for at in position..<(position + length) where at + 3 <= data.count {
                    last[key(at)] = at
                }
                position += length
            }
            frames.append((coder.finish(), end - start))
        }
        return frames
    }
}
