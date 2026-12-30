import Bytes
import BytesTestSupport
import FuzzCore
import FuzzTargets
import Testing

struct TargetTests {
    /// Nothing is wrong with any target's seeds as they are, nor once their checksums are made anew: what a fuzzer says is wrong is the change's doing.
    /// (One after the other: an archive's run keeps its thread waiting for tasks.)
    @Test func findNothingInTheirSeeds() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        for target in Targets.all where !target.isPlanted {
            let body = target.makeBody(directory.url.path)
            for (index, seed) in target.seeds().prefix(6).enumerated() where seed.count <= target.maximumInputByteCount {
                var repaired = seed
                target.repair?(&repaired)
                for input in repaired == seed ? [seed] : [seed, repaired] {
                    if case let .wrong(message) = body(input.span.bytes) { Issue.record("\(target.name), seed \(index): \(message)") }
                }
            }
        }
    }

    @Test func areNamedByTheirBeginnings() {
        #expect(Targets.named("json*").map(\.name) == ["json", "json-records", "json-stream"])
        #expect(Targets.named("planted*").isEmpty)
        #expect(Targets.named("planted-trap").count == 1)
        #expect(Targets.named("nothing").isEmpty)
    }
}
