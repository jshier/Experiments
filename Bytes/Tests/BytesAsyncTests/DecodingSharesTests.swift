import BytesAsync
import Testing

/// How many tasks a large item gets: its part of what nobody has decoded.
struct DecodingSharesTests {
    static func system(_ cores: Int, efficiency: Int = 0) -> SystemResources {
        SystemResources(coreLevels: [.init(.performance, count: cores)] + (efficiency > 0 ? [.init(.efficiency, count: efficiency)] : []), memory: 32 << 30)
    }

    static let mebibyte: UInt64 = 1 << 20

    /// The only item gets every core of whatever machine, or what someone allows.
    @Test(arguments: [4, 8, 24, 32]) func alone(cores: Int) {
        let shares = DecodingShares()
        shares.add(100 * Self.mebibyte)
        let limited = shares.begin(100 * Self.mebibyte, on: Self.system(cores), atMost: 3).lanes
        #expect(limited == 3)
        shares.add(100 * Self.mebibyte)
        let all = shares.begin(100 * Self.mebibyte, on: Self.system(cores), atMost: nil).lanes
        #expect(all == cores)
        shares.add(100 * Self.mebibyte)
        let one = shares.begin(100 * Self.mebibyte, on: Self.system(cores), atMost: 1).lanes
        #expect(one == 1)
    }

    /// Two cores' worth isn't worth it.
    @Test func smallMachines() {
        let shares = DecodingShares()
        shares.add(100 * Self.mebibyte)
        let lanes = shares.begin(100 * Self.mebibyte, on: Self.system(2), atMost: nil).lanes
        #expect(lanes == 1)
    }

    /// Items begun together get no more cores than there are, but for the rounding of each; the last one, alone, gets them all.
    @Test func together() {
        let shares = DecodingShares(), system = Self.system(16)
        let sizes: [UInt64] = [400, 200, 200, 100, 50, 25, 25].map { $0 * Self.mebibyte }
        for size in sizes { shares.add(size) }
        func begin(_ index: Int) -> Int {
            guard index < sizes.count else { return 0 }
            // (Held while the others begin.)
            let part = shares.begin(sizes[index], on: system, atMost: nil)
            let others = begin(index + 1)
            return (part.lanes > 1 ? part.lanes : 0) + others
        }
        let given = begin(0)
        #expect(given >= 12 && given <= 16 + 2, "\(given)")
        shares.add(sizes[0])
        let last = shares.begin(sizes[0], on: system, atMost: nil).lanes
        #expect(last == 16)
    }

    /// Decoded bytes are taken off as they come, the rest as the item ends, also where it had more than it said.
    @Test(arguments: [UInt64(0), 30, 100, 300]) func progress(decoded: UInt64) {
        let shares = DecodingShares(), system = Self.system(16)
        shares.add(200 * Self.mebibyte)
        do {
            var part = shares.begin(100 * Self.mebibyte, on: system, atMost: nil)
            #expect(part.lanes == 8)
            for _ in 0..<decoded { part.add(1 << 20) }
            // The second item's part of what's left while the first is at that point.
            let left = 200 - min(decoded, 100)
            let lanes = shares.begin(100 * Self.mebibyte, on: system, atMost: nil).lanes
            #expect(lanes == Int((1_600.0 / Double(left)).rounded(.up)), "\(left) left")
            shares.add(100 * Self.mebibyte)
        }
        let lanes = shares.begin(100 * Self.mebibyte, on: system, atMost: nil).lanes
        #expect(lanes == 16)
    }

    /// Small items are counted a megabyte at a time.
    @Test func batches() {
        let shares = DecodingShares(), system = Self.system(16)
        shares.add(200 * Self.mebibyte)
        var batch: UInt64 = 0
        for _ in 0..<(100 << 4) { shares.begin(Self.mebibyte >> 4, batched: &batch) }
        #expect(batch == 0)
        let lanes = shares.begin(100 * Self.mebibyte, on: system, atMost: nil).lanes
        #expect(lanes == 16)
    }

    /// What archives say may add up to more than fits, and a client may take off what it never added: neither turns the counting over.
    @Test func neitherOverflowsNorUnderflows() {
        let shares = DecodingShares(), system = Self.system(8)
        shares.remove(1 << 30)
        shares.add(100 * Self.mebibyte)
        var lanes = shares.begin(100 * Self.mebibyte, on: system, atMost: nil).lanes
        #expect(lanes == 8)
        for _ in 0..<8 { shares.add(1 << 61) }
        lanes = shares.begin(1 << 61, on: system, atMost: nil).lanes
        #expect(lanes == 1)
    }
}
