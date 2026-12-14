import Bytes
import BytesTesting
import BytesTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `HuffmanTable.CanonicalCode` against ports of the references it reproduces, for any code lengths: unrar's
/// `MakeDecodeTables`/`DecodeNumber` (`.firstPlace`, codes of up to 15 bits) and libbzip2's
/// `hbCreateDecodeTables`/`GET_MTF_VAL` (`.invalid`, up to 20).
struct CanonicalCodeTests {
    /// A decoded code: the symbol and the code's length, or nil for none.
    typealias Decoded = (symbol: Int, length: Int)?

    /// unrar 7's `MakeDecodeTables` and `DecodeNumber` (`unpack.cpp`, `unpackinline.cpp`), without the quick table:
    /// its result is the same (a code's length is the first whose limit is above the bits).
    struct UnrarReference {
        var decodeLength = [UInt32](repeating: 0, count: 16)
        var decodePosition = [UInt32](repeating: 0, count: 16)
        var decodeNumber: [Int]

        init(lengths: [UInt8]) {
            var lengthCount = [UInt32](repeating: 0, count: 16)
            for length in lengths {
                lengthCount[Int(length & 0xF)] += 1
            }
            lengthCount[0] = 0
            decodeNumber = [Int](repeating: 0, count: lengths.count)
            var upperLimit: UInt32 = 0
            for index in 1..<16 {
                upperLimit += lengthCount[index]
                decodeLength[index] = upperLimit << UInt32(16 - index)
                upperLimit *= 2
                decodePosition[index] = decodePosition[index - 1] + lengthCount[index - 1]
            }
            var position = decodePosition
            for (symbol, length) in lengths.enumerated() where length & 0xF != 0 {
                decodeNumber[Int(position[Int(length & 0xF)])] = symbol
                position[Int(length & 0xF)] += 1
            }
        }

        /// The symbol and length for the next 16 bits.
        func decode(_ next16: UInt32) -> (symbol: Int, length: Int) {
            let bitField = next16 & 0xFFFE
            var bits = 15
            for index in 1..<15 where bitField < decodeLength[index] {
                bits = index
                break
            }
            let distance = (bitField &- decodeLength[bits - 1]) >> UInt32(16 - bits)
            var position = Int(decodePosition[bits] &+ distance)
            if position >= decodeNumber.count { position = 0 }
            return (decodeNumber[position], bits)
        }
    }

    /// libbzip2 1.0.8's `BZ2_hbCreateDecodeTables` and `GET_MTF_VAL` (`huffman.c`, `decompress.c`), lengths 1–20.
    struct BZip2Reference {
        var limit = [Int](repeating: 0, count: 23)
        var base = [Int](repeating: 0, count: 23)
        var perm: [Int] = []
        let minimumLength: Int

        init(lengths: [UInt8]) {
            let lengths = lengths.map(Int.init)
            minimumLength = lengths.min()!
            let maximumLength = lengths.max()!
            for length in minimumLength...maximumLength {
                for (symbol, symbolLength) in lengths.enumerated() where symbolLength == length {
                    perm.append(symbol)
                }
            }
            for length in lengths {
                base[length + 1] += 1
            }
            for index in 1..<23 {
                base[index] += base[index - 1]
            }
            var vec = 0
            for length in minimumLength...maximumLength {
                vec += base[length + 1] - base[length]
                limit[length] = vec - 1
                vec <<= 1
            }
            if minimumLength < maximumLength {
                for length in (minimumLength + 1)...maximumLength {
                    base[length] = ((limit[length - 1] + 1) << 1) - base[length]
                }
            }
        }

        /// The symbol and length for the next 20 bits (left-aligned in `window`'s top), or nil (`BZ_DATA_ERROR`).
        func decode(_ window: UInt64) -> Decoded {
            var length = minimumLength
            var value = Int(window >> UInt64(64 - length))
            while true {
                if length > 20 { return nil }
                if value <= limit[length] { break }
                length += 1
                value = value << 1 | Int(window >> UInt64(64 - length) & 1)
            }
            let place = value - base[length]
            if place < 0 || place >= 258 { return nil }
            // `place` is always below the alphabet (the reference reads stale memory otherwise: never seen).
            precondition(place < perm.count, "libbzip2 would read past its symbols")
            return (perm[place], length)
        }
    }

    /// A code built in its own memory, with entries `symbol << 8` and primary entries `symbol << 8 | length`.
    @safe final class Built {
        let memory: UnsafeMutableRawPointer
        let primary: UnsafeMutablePointer<UInt32>
        let code: HuffmanTable.CanonicalCode<UInt32>
        let primaryBits: Int
        static var long: UInt32 { 0xFFFF_FFFF }

        init(lengths: [UInt8], maximumLength: Int, primaryBits: Int) {
            let byteCount = HuffmanTable.CanonicalCode<UInt32>.byteCount(symbolCount: lengths.count)
            // Unsafe: the code's memory and the primary lookup. Safe: allocated with the sizes the code takes, freed in
            // `deinit`, used only through this object.
            unsafe memory = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
            unsafe primary = UnsafeMutablePointer<UInt32>.allocate(capacity: 1 << primaryBits)
            unsafe code = HuffmanTable.CanonicalCode(memory, symbolCount: lengths.count, maximumLength: maximumLength)
            self.primaryBits = primaryBits
            lengths.withUnsafeBufferPointer { lengths in
                // Unsafe: the build. Safe: `symbolCount` lengths, a `1 << primaryBits` lookup.
                unsafe code.build(
                    lengths: lengths.baseAddress!, primary: primary, primaryBits: primaryBits, long: Self.long,
                    entry: { UInt32($0) << 8 }, withLength: { $0 | UInt32($1) }
                )
            }
        }

        deinit {
            unsafe memory.deallocate()
            unsafe primary.deallocate()
        }

        /// The primary entry for `window`, then the limits from `primaryBits + 1` for a long code.
        func decode(_ window: UInt64, outOfRange: HuffmanTable.OutOfRangeCodes) -> Decoded {
            // Unsafe: a lookup. Safe: the index has the lookup's width.
            let entry = unsafe primary[Int(window >> UInt64(64 - primaryBits))]
            if entry != Self.long { return (Int(entry >> 8), Int(entry & 0xFF)) }
            return full(window, from: primaryBits + 1, outOfRange: outOfRange)
        }

        /// The limits alone, from `firstLength`.
        func full(_ window: UInt64, from firstLength: Int, outOfRange: HuffmanTable.OutOfRangeCodes) -> Decoded {
            let (entry, length, valid) = code.decode(window, from: firstLength, outOfRange: outOfRange)
            return valid ? (Int(entry >> 8), length) : nil
        }
    }

    static func same(_ a: Decoded, _ b: Decoded) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): a.symbol == b.symbol && a.length == b.length
        default: false
        }
    }

    /// Windows to compare: all of `bits` bits (left-aligned, random bits after them), or `samples` random ones plus each
    /// symbol's canonical code and its neighbors.
    static func windows(lengths: [UInt8], allBits: Int?, samples: Int, using generator: inout SplitMix64) -> [UInt64] {
        if let allBits {
            return (0..<(1 << allBits)).map { UInt64($0) << UInt64(64 - allBits) | generator.next() >> UInt64(allBits) }
        }
        var windows = (0..<samples).map { _ in generator.next() }
        // The canonical codes (by length, then symbol), left-aligned, and one below and above each.
        var code: UInt64 = 0
        for length in 1...24 {
            for symbol in lengths.indices where Int(lengths[symbol]) == length {
                for neighbor in [code &- 1, code, code &+ 1] where neighbor < 1 << UInt64(length) {
                    windows.append(neighbor << UInt64(64 - length) | generator.next() >> UInt64(length))
                }
                code &+= 1
            }
            code <<= 1
        }
        return windows
    }

    /// Checks a RAR-shaped code (15 bits, `.firstPlace`) against unrar for every 16-bit window (or a sample): the
    /// primary lookup and the long decode, and the long decode alone from length 1.
    static func checkUnrar(
        _ lengths: [UInt8], primaryBits: Int, allWindows: Bool = true, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let reference = UnrarReference(lengths: lengths)
        let built = Built(lengths: lengths, maximumLength: 15, primaryBits: primaryBits)
        var generator = SplitMix64(seed: UInt64(lengths.count * 31 + primaryBits))
        var failures = 0
        for window in windows(lengths: lengths, allBits: allWindows ? 16 : nil, samples: 2048, using: &generator) {
            let expected = reference.decode(UInt32(window >> 48))
            let viaPrimary = built.decode(window, outOfRange: .firstPlace)
            let full = built.full(window, from: 1, outOfRange: .firstPlace)
            if !same(viaPrimary, expected) || !same(full, expected) {
                failures += 1
                if failures <= 3 {
                    Issue.record(
                        "lengths \(lengths), primary \(primaryBits), window \(String(window >> 48, radix: 2)): \(String(describing: viaPrimary)), \(String(describing: full)), unrar \(expected)",
                        sourceLocation: sourceLocation
                    )
                }
            }
        }
    }

    /// Checks a bzip2-shaped code (20 bits, `.invalid`, lengths 1–20) against libbzip2: every 20-bit window or a sample.
    static func checkBZip2(
        _ lengths: [UInt8], primaryBits: Int, allWindows: Bool, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let reference = BZip2Reference(lengths: lengths)
        let built = Built(lengths: lengths, maximumLength: 20, primaryBits: primaryBits)
        var generator = SplitMix64(seed: UInt64(lengths.count * 37 + primaryBits))
        var failures = 0
        for window in windows(lengths: lengths, allBits: allWindows ? 20 : nil, samples: 4096, using: &generator) {
            let expected = reference.decode(window)
            let viaPrimary = built.decode(window, outOfRange: .invalid)
            let full = built.full(window, from: 1, outOfRange: .invalid)
            if !same(viaPrimary, expected) || !same(full, expected) {
                failures += 1
                if failures <= 3 {
                    Issue.record(
                        "lengths \(lengths), primary \(primaryBits), window \(String(window >> 44, radix: 2)): \(String(describing: viaPrimary)), \(String(describing: full)), libbzip2 \(String(describing: expected))",
                        sourceLocation: sourceLocation
                    )
                }
            }
        }
    }

    // MARK: Shapes

    /// Uniformly random lengths of 0 (when `zeros`) or 1 through `maximumLength`: mostly over-subscribed.
    static func uniform(_ count: Int, maximumLength: Int, zeros: Bool, using generator: inout SplitMix64) -> [UInt8] {
        let low: UInt64 = zeros ? 0 : 1
        return (0..<count).map { _ in UInt8(low + generator.next() % (UInt64(maximumLength) + 1 - low)) }
    }

    /// A complete code (Kraft sum 1) for `used` of `count` symbols (the rest 0): random leaves split until there are
    /// enough.
    static func complete(_ count: Int, used: Int, maximumLength: Int, using generator: inout SplitMix64) -> [UInt8] {
        var leaves = [0]
        while leaves.count < used {
            let candidates = leaves.indices.filter { leaves[$0] < maximumLength }
            let leaf = candidates[Int(generator.next() % UInt64(candidates.count))]
            leaves[leaf] += 1
            leaves.append(leaves[leaf])
        }
        if used == 1 { leaves = [1] }
        var symbols = Array(0..<count)
        for index in symbols.indices.reversed() where index > 0 {
            symbols.swapAt(index, Int(generator.next() % UInt64(index + 1)))
        }
        var lengths = [UInt8](repeating: 0, count: count)
        for (symbol, length) in zip(symbols, leaves) {
            lengths[symbol] = UInt8(length)
        }
        return lengths
    }

    /// The shapes for an alphabet of `count`: random, complete, incomplete, over-subscribed by exactly one code or only
    /// at the deepest length, all at the maximum, all one length, one symbol, and (with `zeros`) none.
    static func shapes(
        _ count: Int, maximumLength: Int, primaryBits: Int, zeros: Bool, using generator: inout SplitMix64
    ) -> [[UInt8]] {
        var shapes: [[UInt8]] = []
        shapes.append(uniform(count, maximumLength: maximumLength, zeros: zeros, using: &generator))
        // Complete codes need room: 2^maximumLength leaves.
        let used = min(count, 1 << min(maximumLength, 20))
        if zeros || used == count {
            let complete = complete(count, used: used, maximumLength: maximumLength, using: &generator)
            shapes.append(complete)
            if count >= 2 {
                // Incomplete: one code longer (its sibling's half of the code space unused).
                if let symbol = complete.indices.first(where: { complete[$0] > 0 && complete[$0] < maximumLength }) {
                    var incomplete = complete
                    incomplete[symbol] += 1
                    shapes.append(incomplete)
                }
                // Over-subscribed by exactly one code: a complete code over all but one symbol, plus one code.
                var overByOne = Self.complete(count, used: count - 1, maximumLength: maximumLength, using: &generator)
                if count - 1 <= 1 << maximumLength, let free = overByOne.firstIndex(of: 0) {
                    overByOne[free] = UInt8(1 + Int(generator.next() % UInt64(maximumLength)))
                    shapes.append(overByOne)
                }
                // Over-subscribed only at the deepest length: a complete code over three quarters of the symbols, the
                // rest at the maximum.
                var deepest = Self.complete(count, used: max(1, count * 3 / 4), maximumLength: maximumLength, using: &generator)
                for symbol in deepest.indices where deepest[symbol] == 0 {
                    deepest[symbol] = UInt8(maximumLength)
                }
                shapes.append(deepest)
            }
            // A primary clipped partway through a length near its width: mostly codes of `primaryBits` - 1 or
            // `primaryBits` bits, over-subscribed when there are more symbols than room, with a few shorter and longer.
            for length in [primaryBits - 1, primaryBits] where length >= 2 {
                var clipped = [UInt8](repeating: UInt8(length), count: count)
                for symbol in clipped.indices where generator.next() % 4 == 0 {
                    let shorter = generator.next() % 4 == 0
                    clipped[symbol] = UInt8(shorter ? length - 1 : min(maximumLength, length + 1 + Int(generator.next() % 3)))
                }
                shapes.append(clipped)
            }
        }
        shapes.append([UInt8](repeating: UInt8(maximumLength), count: count))
        shapes.append([UInt8](repeating: UInt8(1 + Int(generator.next() % UInt64(maximumLength))), count: count))
        if zeros {
            var single = [UInt8](repeating: 0, count: count)
            single[Int(generator.next() % UInt64(count))] = UInt8(1 + Int(generator.next() % UInt64(maximumLength)))
            shapes.append(single)
            shapes.append([UInt8](repeating: 0, count: count))
        } else {
            shapes.append([UInt8](repeating: 1, count: count))
        }
        return shapes
    }

    // MARK: Tests

    /// RAR's alphabets (level, align, length, distance, main) and widths, every shape.
    @Test(arguments: [(20, 7), (16, 7), (44, 9), (64, 10), (80, 10), (306, 11)])
    func unrarShapes(symbolCount: Int, primaryBits: Int) {
        var generator = SplitMix64(seed: UInt64(symbolCount))
        for lengths in Self.shapes(symbolCount, maximumLength: 15, primaryBits: primaryBits, zeros: true, using: &generator) {
            Self.checkUnrar(lengths, primaryBits: primaryBits)
        }
    }

    /// Small alphabets and every primary width, including codes landing in [used symbols, alphabet): symbol 0.
    @Test func unrarSmallAlphabets() {
        var generator = SplitMix64(seed: 9)
        for symbolCount in [1, 2, 3, 5] {
            for primaryBits in 1...11 {
                for lengths in Self.shapes(symbolCount, maximumLength: 15, primaryBits: primaryBits, zeros: true, using: &generator) {
                    Self.checkUnrar(lengths, primaryBits: primaryBits, allWindows: primaryBits == 1 || primaryBits == 11)
                }
            }
        }
        // One 1-bit code for symbol 65 of 306: every `1…` window is 15 bits long; its place is 1 (past the one used
        // symbol, within the alphabet: symbol 0) until the place passes 306 (the first place: symbol 65).
        var lengths = [UInt8](repeating: 0, count: 306)
        lengths[65] = 1
        Self.checkUnrar(lengths, primaryBits: 11)
        let built = Built(lengths: lengths, maximumLength: 15, primaryBits: 11)
        #expect(Self.same(built.decode(0x8000_0000_0000_0000, outOfRange: .firstPlace), (0, 15)))
        #expect(Self.same(built.decode(0xFFFF_0000_0000_0000, outOfRange: .firstPlace), (65, 15)))
    }

    /// bzip2's alphabets (3 through 258) at its 10-bit width, every shape with lengths 1–20; all 2^20 windows for the
    /// smallest.
    @Test(arguments: [3, 4, 7, 50, 258])
    func bzip2Shapes(alphabetSize: Int) {
        var generator = SplitMix64(seed: UInt64(alphabetSize) &* 7)
        for primaryBits in [7, 10] {
            for lengths in Self.shapes(alphabetSize, maximumLength: 20, primaryBits: primaryBits, zeros: false, using: &generator) {
                Self.checkBZip2(lengths, primaryBits: primaryBits, allWindows: alphabetSize == 3 && primaryBits == 10)
            }
        }
    }

    /// Places past the used symbols are invalid, not symbol 0's (`offsets[0]` holds the used count): 1000… past
    /// `[1, 0, 0]`'s one code, 1010… past `[2, 2, 0, 3, 0]`'s.
    @Test(arguments: [15, 20])
    func invalidPastTheUsedSymbols(maximumLength: Int) {
        let one = Built(lengths: [1, 0, 0], maximumLength: maximumLength, primaryBits: 1)
        #expect(one.code.usedSymbolCount == 1)
        #expect(Self.same(one.decode(0x8000_0000_0000_0000, outOfRange: .invalid), nil))
        #expect(Self.same(one.full(0x8000_0000_0000_0000, from: 1, outOfRange: .invalid), nil))
        #expect(Self.same(one.full(0x8000_0000_0000_0000, from: 1, outOfRange: .firstPlace), (0, maximumLength)))
        #expect(Self.same(one.decode(0x7FFF_FFFF_FFFF_FFFF, outOfRange: .invalid), (0, 1)))
        let three = Built(lengths: [2, 2, 0, 3, 0], maximumLength: maximumLength, primaryBits: 2)
        #expect(three.code.usedSymbolCount == 3)
        #expect(Self.same(three.full(0xA000_0000_0000_0000, from: 1, outOfRange: .invalid), nil))
        #expect(Self.same(three.decode(0xA000_0000_0000_0000, outOfRange: .invalid), nil))
        #expect(Self.same(three.decode(0x8000_0000_0000_0000, outOfRange: .invalid), (3, 3)))
        #expect(Self.same(three.decode(0x4000_0000_0000_0000, outOfRange: .invalid), (1, 2)))
    }

    /// A view of fewer symbols than the build's stays within its own entries under `.invalid`: a place past the view's
    /// count is invalid even when the build used it (the review's probe read entry 39 through a 1-symbol view).
    @Test func smallerViewStaysInItsEntries() {
        let lengths = [UInt8](repeating: 6, count: 40)
        let built = Built(lengths: lengths, maximumLength: 15, primaryBits: 1)
        // Unsafe: a second view of the same memory. Safe: it needs fewer bytes than the build's view has.
        let small = unsafe HuffmanTable.CanonicalCode<UInt32>(built.memory, symbolCount: 1, maximumLength: 15)
        #expect(small.usedSymbolCount == 40)
        let (_, length, valid) = small.decode(0x9C00_0000_0000_0000, from: 1, outOfRange: .invalid)
        #expect(length == 6 && !valid)
        #expect(Self.same(built.full(0x9C00_0000_0000_0000, from: 1, outOfRange: .invalid), (39, 6)))
    }

    @Test func byteCounts() {
        #expect(HuffmanTable.CanonicalCode<UInt16>.byteCount(symbolCount: 258) == 1088)
        #expect(HuffmanTable.CanonicalCode<UInt32>.byteCount(symbolCount: 1) == 576)
        #expect(HuffmanTable.CanonicalCode<UInt32>.byteCount(symbolCount: 16) == 576)
        #expect(HuffmanTable.CanonicalCode<UInt32>.byteCount(symbolCount: 17) == 640)
    }

    /// The preconditions trap: a length past the maximum (below 32 and above), a primary wider than the code, lengths
    /// outside 1 through 24, an empty alphabet, a first length outside the code.
    @Test func preconditionsTrap() async {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            _ = Built(lengths: [1, 16, 2], maximumLength: 15, primaryBits: 7)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            _ = Built(lengths: [1, 2, 47], maximumLength: 15, primaryBits: 7)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            _ = Built(lengths: [1, 2, 255], maximumLength: 20, primaryBits: 7)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            _ = Built(lengths: [1, 2, 2], maximumLength: 15, primaryBits: 16)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            _ = Built(lengths: [1, 2, 2], maximumLength: 25, primaryBits: 7)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            _ = Built(lengths: [], maximumLength: 15, primaryBits: 7)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let built = Built(lengths: [1, 2, 2], maximumLength: 15, primaryBits: 7)
            _ = built.full(0, from: 0, outOfRange: .invalid)
        }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let built = Built(lengths: [1, 2, 2], maximumLength: 15, primaryBits: 7)
            _ = built.full(0, from: 16, outOfRange: .invalid)
        }
    }
}

/// The sweep: random alphabets, widths, and shapes, every 16-bit window for RAR's codes and every 20-bit window for a
/// quarter of bzip2's.
@Suite(.bulk) struct CanonicalCodeBulkTests {
    @Test func unrarSweep() {
        var generator = SplitMix64(seed: 11)
        for _ in 0..<300 {
            let symbolCount = 1 + Int(generator.next() % 306)
            let primaryBits = 7 + Int(generator.next() % 5)
            let shapes = CanonicalCodeTests.shapes(symbolCount, maximumLength: 15, primaryBits: primaryBits, zeros: true, using: &generator)
            for lengths in shapes {
                CanonicalCodeTests.checkUnrar(lengths, primaryBits: primaryBits)
            }
        }
    }

    @Test func bzip2Sweep() {
        var generator = SplitMix64(seed: 12)
        for round in 0..<200 {
            let alphabetSize = 3 + Int(generator.next() % 256)
            let primaryBits = 7 + Int(generator.next() % 5)
            let shapes = CanonicalCodeTests.shapes(alphabetSize, maximumLength: 20, primaryBits: primaryBits, zeros: false, using: &generator)
            for lengths in shapes {
                CanonicalCodeTests.checkBZip2(lengths, primaryBits: primaryBits, allWindows: round % 4 == 0)
            }
        }
    }
}
