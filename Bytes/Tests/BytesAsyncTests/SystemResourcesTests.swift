import BytesAsync
import BytesTestSupport
import Testing

/// The description of a machine: this one's, and the ones a format may be asked to run on.
@Suite struct SystemResourcesTests {
    static let m1 = SystemResources(coreLevels: [.init(.performance, count: 4, clusterCores: 4), .init(.efficiency, count: 4, clusterCores: 4)], memory: 8 << 30)
    static let m5Max = SystemResources(
        coreLevels: [.init(.performance, count: 6, clusterCores: 6), .init(.performance, count: 12, clusterCores: 6, speed: 0.7)], memory: 64 << 30
    )
    static let m3Ultra = SystemResources(
        coreLevels: [.init(.performance, count: 24, clusterCores: 6), .init(.efficiency, count: 8, clusterCores: 4)], memory: 256 << 30
    )

    @Test func countsCores() {
        #expect(Self.m1.cores == 8 && Self.m1.performanceCores == 4 && Self.m1.clusterCores == 4)
        // Both levels are performance cores: the first alone is a third of them.
        #expect(Self.m5Max.cores == 18 && Self.m5Max.performanceCores == 18 && Self.m5Max.clusterCores == 6)
        #expect(Self.m3Ultra.cores == 32 && Self.m3Ultra.performanceCores == 24)
        // Nothing but efficiency cores: they're the ones there are.
        let small = SystemResources(coreLevels: [.init(.efficiency, count: 2, speed: 1)], memory: 1 << 30)
        #expect(small.performanceCores == 2 && small.clusterCores == nil)
    }

    /// Cores taken fastest first until they add up, slower levels counted for less.
    @Test func matchesWorkWithCores() {
        #expect(Self.m3Ultra.cores(matching: 5.25) == 6)
        #expect(Self.m3Ultra.cores(matching: 24) == 24)
        #expect(Self.m3Ultra.cores(matching: 24.5) == 26)
        #expect(Self.m1.cores(matching: 4.5) == 6)
        #expect(Self.m1.cores(matching: 5.25) == 8)
        #expect(Self.m5Max.cores(matching: 5.25) == 6)
        #expect(Self.m5Max.cores(matching: 7) == 8)
    }

    /// Never none, never more than there are, whatever is asked for.
    @Test func matchingStaysWithinTheCores() {
        for system in [Self.m1, Self.m5Max, Self.m3Ultra] {
            for count in [-1, 0, 0.001] {
                #expect(system.cores(matching: count) == 1)
            }
            for count in [1e6, Double.greatestFiniteMagnitude, .infinity, .nan] {
                #expect(system.cores(matching: count) == system.cores)
            }
            var last = 0
            for step in 0...400 {
                let cores = system.cores(matching: Double(step) / 10)
                #expect(cores >= last)
                last = cores
            }
        }
    }

    /// This machine, against the test support's own reading of it.
    @Test func readsThisMachine() {
        let current = SystemResources.current
        #expect(current.cores >= 1 && current.performanceCores >= 1 && current.performanceCores <= current.cores)
        #expect(current.coreLevels[0].speed == 1)
        #expect(current.memory >= 1 << 28)
        #expect(current.storage == nil)
        #if canImport(Darwin)
        #expect(current.cores == Machine.cores)
        #endif
    }
}
