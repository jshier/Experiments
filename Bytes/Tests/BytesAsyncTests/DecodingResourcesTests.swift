import BytesAsync
import Testing

/// Decoders and memory for described machines (`NativeArchives/RESULTS.md`, "The sweeps behind the rules").
@Suite struct DecodingResourcesTests {
    static let machines: [SystemResources] = [
        SystemResourcesTests.m1, SystemResourcesTests.m5Max, SystemResourcesTests.m3Ultra,
        // An M5, an M5 Pro, a guess at an M5 Ultra, one core, and a virtual machine that says nothing of its cores.
        SystemResources(coreLevels: [.init(.performance, count: 4, clusterCores: 4), .init(.efficiency, count: 6, clusterCores: 6)], memory: 16 << 30),
        SystemResources(
            coreLevels: [.init(.performance, count: 5, clusterCores: 5), .init(.performance, count: 10, clusterCores: 5, speed: 0.7)], memory: 24 << 30
        ),
        SystemResources(
            coreLevels: [.init(.performance, count: 12, clusterCores: 6), .init(.performance, count: 24, clusterCores: 6, speed: 0.7)],
            memory: 512 << 30
        ),
        SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 1 << 30),
        SystemResources(coreLevels: [.init(.performance, count: 4)], memory: 4 << 30),
    ]
    /// LZ4, LZFSE, Zstandard, zlib, and LZMA, about.
    static let rates = [2.4e9, 1.6e9, 1.4e9, 1.1e9, 0.15e9]

    /// The counts measured best (or as good as any) on an M3 Ultra.
    @Test func matchesTheMeasurements() {
        let system = SystemResourcesTests.m3Ultra
        #expect(Self.rates.map { system.decoders(decodingAt: $0, into: .memory) } == [32, 32, 32, 32, 32])
        #expect(Self.rates.map { system.decoders(decodingAt: $0, into: .oneFile) } == [5, 7, 8, 10, 32])
        #expect(Self.rates.map { system.decoders(decodingAt: $0, into: .files) } == [8, 11, 13, 16, 32])
        #expect(system.decoders(decodingAt: 2.4e9, consumedInOrderAt: 10.5e9) == 6)
    }

    /// An M1's four fast cores aren't enough for the same writes, so its slow ones help; an M5 Max's second level too.
    @Test func scalesToOtherMacs() {
        #expect(Self.rates.map { SystemResourcesTests.m1.decoders(decodingAt: $0, into: .oneFile) } == [5, 8, 8, 8, 8])
        #expect(Self.rates.map { SystemResourcesTests.m1.decoders(decodingAt: $0, into: .files) } == [8, 8, 8, 8, 8])
        #expect(Self.rates.map { SystemResourcesTests.m5Max.decoders(decodingAt: $0, into: .oneFile) } == [5, 7, 8, 11, 18])
    }

    /// Units sized by what the cores do together: claimed one after another by all of them, the last is done within half again of the ideal time (which
    /// the slowest core starting last would cost), and there are no more units than that takes.
    @Test func unitsFollowTheCores() {
        for system in Self.machines {
            for decoders in 1...(system.cores + 2) {
                var speeds: [Double] = []
                for level in system.coreLevels { speeds += [Double](repeating: level.speed, count: level.count) }
                speeds = Array(speeds.prefix(decoders))
                let bytes = 1 << 30, unit = system.decodingUnit(of: bytes, decoders: decoders)
                let ideal = Double(bytes) / speeds.reduce(0, +)
                // Each unit goes to whoever is free first: the slowest of them, to be as bad as it can.
                var free = [Double](repeating: 0, count: speeds.count), left = bytes
                while left > 0 {
                    let next = free.indices.min { (free[$0], speeds[$0]) < (free[$1], speeds[$1]) }!
                    free[next] += Double(min(unit, left)) / speeds[next]
                    left -= unit
                }
                #expect(free.max()! < 1.34 * ideal, "\(system.coreLevels), \(decoders) decoders")
                #expect(bytes / unit <= 3 * decoders * 3, "\(system.coreLevels), \(decoders) decoders")
            }
            #expect(system.decodingUnit(of: 0, decoders: 0) == 1)
        }
        #expect(SystemResourcesTests.m1.decodingUnit(of: 42 << 20, decoders: 8) == 1 << 20)
        #expect(SystemResourcesTests.m1.decodingUnit(of: 12 << 20, decoders: 4) == 1 << 20)
        #expect(SystemResourcesTests.m3Ultra.decodingUnit(of: 204 << 20, decoders: 32) == 1 << 20)
    }

    /// From one core to all of them, more for more output's worth of work, and never more for a slower disk.
    @Test func staysWithinTheMachine() {
        for system in Self.machines {
            for output in DecodedOutput.allCases {
                var last = 0
                for rate in Self.rates + [1e6, 1] {
                    let count = system.decoders(decodingAt: rate, into: output)
                    #expect((1...system.cores).contains(count) && count >= last)
                    last = count
                    var slower = count
                    for writeRate in [1e12, 14e9, 8.5e9, 3e9, 1e9, 1e8, 1] {
                        var system = system
                        system.storage = .init(writeRate: writeRate)
                        let limited = system.decoders(decodingAt: rate, into: output)
                        #expect(limited >= 1 && limited <= slower)
                        if output == .memory { #expect(limited == system.cores) }
                        slower = limited
                    }
                }
            }
            #expect((1...system.cores).contains(system.archiveDecoders(into: .files)))
            #expect(system.archiveDecoders(into: .memory) == system.cores)
        }
    }

    /// A slow volume needs few of the fast formats' decoders, and still several of LZMA's.
    @Test func followsTheDisk() {
        var system = SystemResourcesTests.m3Ultra
        system.storage = .init(writeRate: 1e9)
        #expect(Self.rates.map { system.decoders(decodingAt: $0, into: .oneFile) } == [1, 2, 2, 2, 14])
        #expect(system.archiveDecoders(into: .files) == 32)
        // Nor any of the slowest methods', until the disk is slower still.
        system.storage = .init(writeRate: 0.4e9)
        #expect(system.archiveDecoders(into: .files) == 16)
        // A disk faster than a core writes changes nothing.
        system.storage = .init(writeRate: 14e9)
        #expect(system.decoders(decodingAt: 1.4e9, into: .oneFile) == 8)
    }

    /// Decoders whose dictionaries the budget won't hold at once: what it holds, or the performance cores.
    @Test func followsTheDictionaries() {
        let system = SystemResourcesTests.m3Ultra, m1 = SystemResourcesTests.m1
        func count(_ system: SystemResources, each mebibytes: Int) -> Int {
            system.archiveDecoders(into: .files, each: mebibytes << 20, within: 1 << 30)
        }
        #expect([0, 16, 32, 36, 64, 2_048].map { count(system, each: $0) } == [32, 32, 32, 28, 24, 24])
        #expect([0, 64, 128, 170, 512].map { count(m1, each: $0) } == [8, 8, 8, 6, 4])
        // A slow disk's count is never raised.
        var slow = system
        slow.storage = .init(writeRate: 0.1e9)
        #expect(count(slow, each: 512) == 4)
    }

    /// Budgets by memory, down to machines whose share is under the floor (1, 2, and 4 GB), which then wins.
    @Test func memoryBudgets() {
        func budgets(_ system: SystemResources) -> [Int] { [system.decodedChunkMemory >> 20, system.dictionaryMemory >> 20] }
        #expect(budgets(SystemResourcesTests.m3Ultra) == [768, 1_024])
        #expect(budgets(SystemResourcesTests.m5Max) == [576, 1_024])
        #expect(budgets(SystemResourcesTests.m1) == [256, 512])
        for memory in [1, 2, 4] {
            let small = SystemResources(coreLevels: [.init(.performance, count: 4)], memory: memory << 30)
            #expect(budgets(small) == [256, 256])
        }
        #expect(SystemResourcesTests.m1.memoryBudget(100, share: 8, floor: 512) == 100)
    }
}
