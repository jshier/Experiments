import AsyncSequenceLaziness
import Testing

/// `compactMap(\.property).first(where: { _ in true })` over every kind of source: the time limit only catches a hang.
@Suite(.timeLimit(.minutes(1)))
struct CompactMapFirstTests {
    /// The first match comes back after the source was asked for exactly the items up to it, with the source's iterator
    /// already released, whatever the source does afterwards; without a match, `nil` once the source ends.
    @Test(arguments: Scenario.all)
    func stopsAtTheFirstMatch(_ scenario: Scenario) async throws {
        let outcome = try await scenario.run()
        #expect(outcome == scenario.expected)
    }

    /// Every source runs with and without a match, and with every tail it can have.
    @Test
    func everySourceIsCovered() {
        for source in Source.allCases {
            let scenarios = Scenario.all.filter { $0.source == source }
            #expect(Set(scenarios.filter { $0.elements == .matchAtThird }.map(\.tail)) == Set(source.tails))
            #expect(scenarios.contains { $0.elements == .noMatch })
        }
    }
}
