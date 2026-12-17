import AsyncSequenceLaziness
import Foundation

// Part 1: every scenario's result from `compactMap(\.property).first(where: { _ in true })` and what the source was
// asked for.
// Part 2: what each source's producer side was told when the consumer stopped, and when, with and without `.lazy`.
// Exits 1 if any scenario of either part differs from what it should give.
// Both tab-separated, a blank line between them.

print(["source", "elements", "tail", "value", "pulls", "trace", "as expected"].joined(separator: "\t"))
var differing = 0
for scenario in Scenario.all {
    let outcome = try await scenario.run()
    let matches = outcome == scenario.expected
    if !matches { differing += 1 }
    print([
        scenario.source.rawValue,
        scenario.elements.rawValue,
        scenario.tail.rawValue,
        outcome.value.map(String.init) ?? "nil",
        String(outcome.pulls),
        outcome.events.map(\.description).joined(separator: " "),
        matches ? "yes" : "NO (expected \(scenario.expected))",
    ].joined(separator: "\t"))
}

FileHandle.standardError.write(Data("\(Scenario.all.count) scenarios, \(differing) differing\n".utf8))

func signals(_ signals: [String]) -> String {
    signals.isEmpty ? "-" : signals.joined(separator: ", ")
}

print()
print([
    "modifier", "source", "holding", "ending", "value", "trace", "at return", "chain released", "all released",
    "yield after", "as expected",
].joined(separator: "\t"))
for scenario in TerminationScenario.all {
    let outcome = try await scenario.run()
    let matches = outcome == scenario.expected
    if !matches { differing += 1 }
    print([
        scenario.modifier.rawValue,
        scenario.source.rawValue,
        scenario.holding.rawValue,
        scenario.ending.rawValue,
        outcome.value.map(String.init) ?? "nil",
        outcome.events.map(\.description).joined(separator: " "),
        signals(outcome.atReturn),
        signals(outcome.chainReleased),
        signals(outcome.allReleased),
        outcome.yieldAfter ?? "-",
        matches ? "yes" : "NO",
    ].joined(separator: "\t"))
}

FileHandle.standardError.write(Data("\(TerminationScenario.all.count) termination scenarios; \(differing) differing in all\n".utf8))

exit(differing == 0 ? 0 : 1)
