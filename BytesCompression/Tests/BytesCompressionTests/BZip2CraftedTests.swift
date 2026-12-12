import Bytes
import BytesCompression
import BytesTestSupport
import CBZip2
import Testing

/// bzip2 blocks written by hand with code lengths encoders never write: over-subscribed (by one code, only at the
/// deepest length, all at one short length, at random) and incomplete tables, decoded by libbzip2 and by the decoder.
/// libbzip2 decodes any lengths of 1 through 20 (`hbCreateDecodeTables`, `GET_MTF_VAL`); the decoder must give the
/// same bytes, or fail where it fails.
struct BZip2CraftedTests {
    /// Bits, most significant first.
    struct Writer {
        var bytes: [UInt8] = []
        var pending: UInt64 = 0
        var pendingCount = 0

        mutating func write(_ value: UInt64, _ count: Int) {
            pending = pending << UInt64(count) | value & ((1 << UInt64(count)) - 1)
            pendingCount += count
            while pendingCount >= 8 {
                pendingCount -= 8
                bytes.append(UInt8(truncatingIfNeeded: pending >> UInt64(pendingCount)))
            }
        }

        func finished() -> [UInt8] {
            pendingCount == 0 ? bytes : bytes + [UInt8(truncatingIfNeeded: pending << UInt64(8 - pendingCount))]
        }
    }

    /// Canonical codes as bzip2 assigns them (by length, then symbol), and whether each can be written: its code fits
    /// its length, and no shorter length's codes take its prefix (in an over-subscribed code they can).
    static func codes(_ lengths: [UInt8]) -> [(code: UInt64, length: Int)?] {
        var counts = [Int](repeating: 0, count: 21)
        for length in lengths {
            counts[Int(length)] += 1
        }
        var first = [UInt64](repeating: 0, count: 22)
        for length in 1...20 {
            first[length + 1] = (first[length] + UInt64(counts[length])) << 1
        }
        var next = first
        return lengths.map { length in
            let length = Int(length)
            let code = next[length]
            next[length] += 1
            guard code < 1 << UInt64(length) else { return nil }
            for shorter in 1..<length where counts[shorter] > 0 && code >> UInt64(length - shorter) < first[shorter] + UInt64(counts[shorter]) {
                return nil
            }
            return (code, length)
        }
    }

    /// A one-block stream: `used` bytes in the symbol map, `tables` (each `used` + 2 lengths), `symbols` (MTF values
    /// and runs, without the end of the block) coded with a table chosen per 50 by `selectors`, then the end of the block.
    /// `invalidAt`: a symbol index where `invalid` (a code and its length) is written instead.
    static func stream(
        used: [UInt8], tables: [[UInt8]], selectors: [Int], symbols: [Int], origin: Int, blockCRC: UInt32,
        invalid: (at: Int, code: UInt64, length: Int)? = nil
    ) -> [UInt8]? {
        let alphabetSize = used.count + 2
        let codes = tables.map(Self.codes)
        var writer = Writer()
        for byte in Array("BZh9".utf8) {
            writer.write(UInt64(byte), 8)
        }
        writer.write(0x3141_5926_5359, 48)
        writer.write(UInt64(blockCRC), 32)
        writer.write(0, 1)
        writer.write(UInt64(origin), 24)
        var ranges: UInt64 = 0
        for byte in used {
            ranges |= 0x8000 >> UInt64(byte / 16)
        }
        writer.write(ranges, 16)
        for range in 0..<16 where ranges & (0x8000 >> UInt64(range)) != 0 {
            var bits: UInt64 = 0
            for byte in used where Int(byte / 16) == range {
                bits |= 0x8000 >> UInt64(byte % 16)
            }
            writer.write(bits, 16)
        }
        writer.write(UInt64(tables.count), 3)
        writer.write(UInt64(selectors.count), 15)
        var order = Array(0..<tables.count)
        for selector in selectors {
            let index = order.firstIndex(of: selector)!
            for _ in 0..<index {
                writer.write(1, 1)
            }
            writer.write(0, 1)
            order.remove(at: index)
            order.insert(selector, at: 0)
        }
        for table in tables {
            precondition(table.count == alphabetSize)
            var current = Int(table[0])
            writer.write(UInt64(current), 5)
            for length in table {
                while current != Int(length) {
                    writer.write(current < Int(length) ? 0b10 : 0b11, 2)
                    current += current < Int(length) ? 1 : -1
                }
                writer.write(0, 1)
            }
        }
        for (index, symbol) in (symbols + [alphabetSize - 1]).enumerated() {
            if let invalid, invalid.at == index {
                writer.write(invalid.code, invalid.length)
                continue
            }
            guard let code = codes[selectors[index / 50]][symbol] else { return nil }
            writer.write(code.code, code.length)
        }
        writer.write(0x1772_4538_5090, 48)
        writer.write(UInt64(blockCRC), 32)
        return writer.finished()
    }

    /// libbzip2's output for `stream` up to its first error, through `BZ2_bzDecompress`: the block's bytes are written
    /// before its CRC is checked, so this is the output a wrong CRC hides.
    static func referenceOutputIgnoringCRC(_ stream: [UInt8]) -> [UInt8] {
        var state = bz_stream()
        guard BZ2_bzDecompressInit(&state, 0, 0) == BZ_OK else { return [] }
        defer { BZ2_bzDecompressEnd(&state) }
        var input = stream
        var output = [UInt8](repeating: 0, count: 1 << 22)
        return input.withUnsafeMutableBufferPointer { input in
            output.withUnsafeMutableBufferPointer { output in
                state.next_in = UnsafeMutableRawPointer(input.baseAddress!).assumingMemoryBound(to: CChar.self)
                state.avail_in = UInt32(input.count)
                state.next_out = UnsafeMutableRawPointer(output.baseAddress!).assumingMemoryBound(to: CChar.self)
                state.avail_out = UInt32(output.count)
                _ = BZ2_bzDecompress(&state)
                return Array(output.prefix(Int(state.total_out_lo32)))
            }
        }
    }

    /// A real block's symbols: bytes of `used` (mostly a few of them, in runs, so the move-to-front values are small),
    /// sorted as bzip2 sorts (the rotations' last column), then moved to front and their zero runs written in RUNA
    /// and RUNB. Random symbols wouldn't do: their links make several cycles, which decoders walk differently.
    ///
    /// - Returns: The symbols (without the end of the block) and the original's row, or nil for a periodic block.
    static func block(used: [UInt8], using generator: inout SplitMix64) -> (symbols: [Int], origin: Int)? {
        let count = 60 + Int(generator.next() % 300)
        let common = (0..<3).map { _ in used[Int(generator.next() % UInt64(used.count))] }
        var data: [UInt8] = []
        while data.count < count {
            let byte = generator.next() % 8 == 0 ? used[Int(generator.next() % UInt64(used.count))] : common[Int(generator.next() % 3)]
            data += repeatElement(byte, count: 1 + Int(generator.next() % 3))
        }
        let length = data.count
        for period in 1..<length where length % period == 0 && (0..<length).allSatisfy({ data[$0] == data[($0 + period) % length] }) {
            return nil
        }
        let rows = (0..<length).sorted { first, second in
            for offset in 0..<length where data[(first + offset) % length] != data[(second + offset) % length] {
                return data[(first + offset) % length] < data[(second + offset) % length]
            }
            return false
        }
        var order = used
        var symbols: [Int] = []
        var zeros = 0
        func flushZeros() {
            guard zeros > 0 else { return }
            var run = zeros - 1
            while true {
                symbols.append(run & 1)
                if run < 2 { break }
                run = (run - 2) / 2
            }
            zeros = 0
        }
        for row in rows {
            let byte = data[(row + length - 1) % length]
            let index = order.firstIndex(of: byte)!
            if index == 0 {
                zeros += 1
                continue
            }
            flushZeros()
            symbols.append(index + 1)
            order.remove(at: index)
            order.insert(byte, at: 0)
        }
        flushZeros()
        return (symbols, rows.firstIndex(of: 0)!)
    }

    /// Writes a block with `tables`, its CRC made right from libbzip2's output, and compares libbzip2 and the decoder.
    ///
    /// - Returns: Whether libbzip2 decoded it (false: both failed).
    @discardableResult
    static func check(
        tables: [[UInt8]], used: [UInt8], seed: UInt64, invalid: (at: Int, code: UInt64, length: Int)? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> Bool? {
        var generator = SplitMix64(seed: seed)
        guard let (symbols, origin) = Self.block(used: used, using: &generator) else { return nil }
        let codes = tables.map(Self.codes)
        // Each group of 50 (the end of the block in the last) coded with a table that can write all its symbols.
        var selectors: [Int] = []
        for group in stride(from: 0, through: symbols.count, by: 50) {
            let needed = Set((symbols + [used.count + 1])[group..<min(group + 50, symbols.count + 1)])
            let able = tables.indices.filter { table in needed.allSatisfy { codes[table][$0] != nil } }
            guard !able.isEmpty else { return nil }
            selectors.append(able[Int(generator.next() % UInt64(able.count))])
        }
        guard let unchecked = stream(
            used: used, tables: tables, selectors: selectors, symbols: symbols, origin: origin, blockCRC: 0, invalid: invalid
        ) else { return nil }
        let produced = referenceOutputIgnoringCRC(unchecked)
        let crc = bzip2ReferenceCRC(produced)
        let packed = stream(
            used: used, tables: tables, selectors: selectors, symbols: symbols, origin: origin, blockCRC: crc, invalid: invalid
        )!
        let expected = bzip2ReferenceDecompress(packed, capacity: 1 << 22)
        var decoder = BZip2Decoder()
        let result = bzip2Decode(packed, capacity: 1 << 22, decoder: &decoder)
        switch (expected, result) {
        case let (expected?, .success(decoded)):
            #expect(decoded.output == expected, "tables \(tables)", sourceLocation: sourceLocation)
        case let (nil, .failure(error)):
            // An unassigned code is rejected where it's read, not by the checksum of what a misreading made.
            #expect(invalid == nil || error != .checksumMismatch, "tables \(tables)", sourceLocation: sourceLocation)
        case let (expected?, .failure(error)):
            Issue.record("libbzip2 decoded \(expected.count) bytes, the decoder threw \(error): tables \(tables)", sourceLocation: sourceLocation)
        case let (nil, .success(decoded)):
            Issue.record("libbzip2 failed, the decoder gave \(decoded.output.count) bytes: tables \(tables)", sourceLocation: sourceLocation)
        }
        return expected != nil
    }

    /// The map's bytes: `count` distinct, spread over the ranges.
    static func used(_ count: Int, seed: UInt64) -> [UInt8] {
        var generator = SplitMix64(seed: seed)
        var bytes = Set<UInt8>()
        while bytes.count < count {
            bytes.insert(UInt8(truncatingIfNeeded: generator.next()))
        }
        return bytes.sorted()
    }

    /// A complete code (Kraft sum 1) of `count` lengths of at most `maximum`: `deepest` splits of the deepest leaf
    /// first (a chain of lengths down to `deepest`), then random splits. Shuffled, the end of the block (the last)
    /// left with the shortest.
    static func complete(_ count: Int, maximum: Int = 20, deepest: Int = 0, using generator: inout SplitMix64) -> [UInt8] {
        var leaves = [0]
        while leaves.count < count {
            let candidates = leaves.indices.filter { leaves[$0] < maximum }
            let deepestLeaf = leaves.indices.max { leaves[$0] < leaves[$1] }!
            let leaf = leaves[deepestLeaf] < deepest ? deepestLeaf : candidates[Int(generator.next() % UInt64(candidates.count))]
            leaves[leaf] += 1
            leaves.append(leaves[leaf])
        }
        leaves.sort(by: >)
        var lengths = leaves.map { UInt8($0) }
        for index in (1..<(count - 1)).reversed() {
            lengths.swapAt(index, Int(generator.next() % UInt64(index + 1)))
        }
        return lengths
    }

    /// One code too many, only at the deepest length: one of the deepest lengths shortened by one.
    static func overByOne(_ complete: [UInt8]) -> [UInt8] {
        var lengths = complete
        let deepest = lengths.indices.max { lengths[$0] < lengths[$1] }!
        if lengths[deepest] > 1 { lengths[deepest] -= 1 }
        return lengths
    }

    /// Over-subscribed by one, only at the deepest length (also at 20 bits), all at one short length, and uniformly
    /// random; a complete table beside them, from the smallest alphabet up.
    @Test(arguments: [2, 3, 10, 40, 100])
    func overSubscribed(usedCount: Int) {
        var generator = SplitMix64(seed: UInt64(usedCount))
        let used = Self.used(usedCount, seed: UInt64(usedCount) &+ 100)
        let alphabetSize = usedCount + 2
        var decoded = 0
        for round in 0..<10 {
            let complete = Self.complete(alphabetSize, using: &generator)
            let byOne = Self.overByOne(complete)
            let deep = Self.overByOne(Self.complete(alphabetSize, deepest: min(20, alphabetSize - 1), using: &generator))
            let short = [UInt8](repeating: UInt8(1 + round % 4), count: alphabetSize)
            let uniform = (0..<alphabetSize).map { _ in UInt8(1 + generator.next() % 20) }
            for tables in [[byOne, complete], [deep, complete], [deep, deep], [short, complete], [uniform, byOne, deep]] where Self.check(
                tables: tables, used: used, seed: generator.next()
            ) == true {
                decoded += 1
            }
        }
        #expect(decoded >= 10)
    }

    /// Incomplete tables, all at 20 bits among them: what they assign decodes alike, and a code past every assigned
    /// one fails in both.
    @Test(arguments: [2, 3, 10, 60])
    func incomplete(usedCount: Int) {
        var generator = SplitMix64(seed: UInt64(usedCount) &* 3)
        let used = Self.used(usedCount, seed: UInt64(usedCount) &+ 200)
        let alphabetSize = usedCount + 2
        var decoded = 0
        for _ in 0..<10 {
            var incomplete = Self.complete(alphabetSize, maximum: 18, using: &generator)
            let longest = incomplete.indices.max { incomplete[$0] < incomplete[$1] }!
            incomplete[longest] += 2 // the last quarter of its room unassigned: all ones
            let atMaximum = [UInt8](repeating: 20, count: alphabetSize)
            for tables in [[incomplete, incomplete], [atMaximum, incomplete], [atMaximum, atMaximum]] {
                if Self.check(tables: tables, used: used, seed: generator.next()) == true { decoded += 1 }
                // Twenty ones: no code in any of them.
                #expect(Self.check(tables: tables, used: used, seed: generator.next(), invalid: (at: 7, code: 0xF_FFFF, length: 20)) != true)
            }
        }
        #expect(decoded >= 10)
    }
}
