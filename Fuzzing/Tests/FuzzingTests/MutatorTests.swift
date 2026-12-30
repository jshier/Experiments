import FuzzCore
import Testing

struct MutatorTests {
    @Test func repeatsBySeed() {
        #expect(inputs(seed: 5) == inputs(seed: 5))
        #expect(inputs(seed: 5) != inputs(seed: 6))
    }

    private func inputs(seed: UInt64) -> [[UInt8]] {
        var mutator = Mutator(seed: seed, dictionary: [[1, 2, 3]], maximumByteCount: 100)
        var input = [UInt8](0..<60)
        return (0..<2000).map { _ in
            mutator.mutate(&input, with: [9, 8, 7])
            return input
        }
    }

    @Test func staysWithinItsLimit() {
        #expect(inputs(seed: 1).allSatisfy { $0.count <= 100 })
    }
}
