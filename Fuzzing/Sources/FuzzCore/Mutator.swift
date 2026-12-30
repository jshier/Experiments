/// Changes inputs. What it does follows from its seed alone.
public struct Mutator {
    /// SplitMix64: a few lines, so that a run's seed means the same whatever Swift's generators do.
    public struct Random: RandomNumberGenerator {
        var state: UInt64

        public init(seed: UInt64) { state = seed }

        public mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// Less than `bound`, which is at least 1.
        public mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    /// Sizes and counts that code gets wrong: around 0, powers of 2, and the types' limits.
    static let integers: [UInt64] = {
        var all: [UInt64] = [0, 1, 2, 3, 100, 0x7FFF_FFFF, .max, UInt64(Int64.max)]
        for bit in stride(from: 4, through: 63, by: 1) { all += [(1 << bit) - 1, 1 << bit, (1 << bit) + 1] }
        return all + [UInt64(bitPattern: -1), UInt64(bitPattern: -2), UInt64(bitPattern: -128), 0xFFFF_FFFE]
    }()

    public var random: Random
    let dictionary: [[UInt8]]
    let limit: Int

    public init(seed: UInt64, dictionary: [[UInt8]] = [], maximumByteCount: Int) {
        random = Random(seed: seed)
        self.dictionary = dictionary
        limit = maximumByteCount
    }

    /// Changes `bytes` in one to eight ways, one of which may take a part of `other`.
    public mutating func mutate(_ bytes: inout [UInt8], with other: [UInt8]) {
        for _ in 0..<(1 << random.below(4)) { mutateOnce(&bytes, with: other) }
        if bytes.count > limit { bytes.removeLast(bytes.count - limit) }
    }

    /// A place in the input: often near its start or its end, where headers and trailers are.
    private mutating func place(_ count: Int) -> Int {
        switch random.below(4) {
        case 0: random.below(min(count, 64))
        case 1: count - 1 - random.below(min(count, 64))
        default: random.below(count)
        }
    }

    /// A length: short ones as often as long ones.
    private mutating func length(_ most: Int) -> Int { 1 + random.below(min(most, 1 << random.below(17))) }

    private mutating func mutateOnce(_ bytes: inout [UInt8], with other: [UInt8]) {
        guard !bytes.isEmpty else {
            bytes = random.below(2) == 0 && !other.isEmpty ? other : [UInt8(truncatingIfNeeded: random.next())]
            return
        }
        let at = place(bytes.count)
        switch random.below(16) {
        case 0, 1:
            bytes[at] ^= 1 << random.below(8)
        case 2, 3:
            bytes[at] = UInt8(truncatingIfNeeded: random.next())
        case 4:
            bytes[at] = [0, 1, 0x7F, 0x80, 0xFF, 0xFE][random.below(6)]
        case 5, 6:
            putInteger(&bytes, at, Self.integers[random.below(Self.integers.count)])
        case 7, 8:
            nudgeInteger(&bytes, at)
        case 9:
            bytes.removeSubrange(at..<min(bytes.count, at + length(bytes.count)))
        case 10:
            // A block, copied to another place: in the way, or over what's there.
            let from = random.below(bytes.count)
            let block = Array(bytes[from..<min(bytes.count, from + length(bytes.count))])
            put(block, in: &bytes, at)
        case 11:
            let block = [UInt8](repeating: [0, 0xFF, bytes[at], UInt8(truncatingIfNeeded: random.next())][random.below(4)], count: length(limit))
            put(block, in: &bytes, at)
        case 12:
            guard !other.isEmpty else { return }
            let from = random.below(other.count)
            put(Array(other[from..<min(other.count, from + length(other.count))]), in: &bytes, at)
        case 13:
            // This one's start with the other's end.
            guard !other.isEmpty else { return }
            bytes.replaceSubrange(at..., with: other[min(at, random.below(other.count))...])
        case 14:
            guard !dictionary.isEmpty else { return }
            put(dictionary[random.below(dictionary.count)], in: &bytes, at)
        default:
            if random.below(4) == 0 { bytes.removeLast(bytes.count - at) } else { bytes.swapAt(at, random.below(bytes.count)) }
        }
    }

    private mutating func put(_ block: [UInt8], in bytes: inout [UInt8], _ at: Int) {
        if random.below(2) == 0 {
            bytes.insert(contentsOf: block, at: at)
        } else {
            bytes.replaceSubrange(at..<min(bytes.count, at + block.count), with: block)
        }
    }

    private mutating func width(_ room: Int) -> Int {
        var width = 1 << random.below(4)
        while width > room { width /= 2 }
        return width
    }

    private mutating func putInteger(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        let width = width(bytes.count - at), isBig = random.below(2) == 0
        for index in 0..<width { bytes[at + (isBig ? width - 1 - index : index)] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))) }
    }

    /// Adds a little to the integer that's there, or takes it away: a size edited.
    private mutating func nudgeInteger(_ bytes: inout [UInt8], _ at: Int) {
        let width = width(bytes.count - at), isBig = random.below(2) == 0
        var value: UInt64 = 0
        for index in 0..<width { value |= UInt64(bytes[at + (isBig ? width - 1 - index : index)]) << (8 * UInt64(index)) }
        let change = UInt64(1 + random.below(35))
        value = random.below(2) == 0 ? value &+ change : value &- change
        for index in 0..<width { bytes[at + (isBig ? width - 1 - index : index)] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))) }
    }
}
