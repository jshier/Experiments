import Benchmark
import Examples
import Foundation

// Common advice, finding bytes, and HTTP headers. Each row's iteration is the unit named in its group comment;
// the tables in RESULTS.md divide by the units.
//
// Registration makes only names and `Lazy` fixtures (every process runs the whole registration closure, whichever
// benchmark it is asked to run); a benchmark's `setup` builds its fixture and checks the answer once, outside the
// measured closure.

/// A value made on first use.
final class Lazy<Value>: @unchecked Sendable { // Read by the one benchmark a process runs, on one thread.
    private var make: (() -> Value)?
    private var made: Value?
    init(_ make: @escaping () -> Value) { self.make = make }
    var value: Value {
        if let made { return made }
        let value = make!()
        made = value
        make = nil
        return value
    }
}

/// Registers `name`: `run` once per scaled iteration on the fixture; setup builds the fixture and checks one run's result.
func register<F, R>(
    _ name: String, _ configuration: Benchmark.Configuration, _ fixture: Lazy<F>,
    check: @escaping @Sendable (F, R) -> Bool = { _, _ in true }, _ run: @escaping @Sendable (F) -> R
) {
    Benchmark(name, configuration: configuration) { benchmark in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations { blackHole(run(identity(fixture))) }
    } setup: {
        let fixture = fixture.value
        precondition(check(fixture, run(fixture)), "\(name): wrong result")
    }
}

struct Keys { var array: [Int]; var set: Set<Int>; var keys: [Int] }

let benchmarks: @Sendable () -> Void = {
    // The principles slides' examples, one file each (PrinciplesA.swift: principles 1 to 5; PrinciplesB.swift: 6 to 10).
    registerPrinciplesA()
    registerPrinciplesB()
    let metrics: [BenchmarkMetric] = [.wallClock, .cpuTotal, .instructions, .cycles, .mallocCountTotal, .throughput]
    func configuration(scale: BenchmarkScalingFactor = .one, iterations: Int = 500) -> Benchmark.Configuration {
        .init(metrics: metrics, warmupIterations: 3, scalingFactor: scale, maxDuration: .seconds(1), maxIterations: iterations)
    }

    // MARK: Array.contains vs Set.contains. One iteration: 1,000 lookups, half of them hits.

    for size in [100, 10_000] {
        let fixture = Lazy { () -> Keys in
            var state: UInt64 = 42
            let keys: [Int] = (0..<1000).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int(state >> 33) % (size * 2)
            }
            return Keys(array: Array(0..<size), set: Set(0..<size), keys: keys)
        }
        let expected = Lazy { hitsInArray(fixture.value.array, fixture.value.keys) }
        register("Advice, 1,000 lookups in \(size): Array.contains", configuration(), fixture,
                 check: { _, hits in hits == expected.value }) { hitsInArray($0.array, $0.keys) }
        register("Advice, 1,000 lookups in \(size): Set.contains", configuration(), fixture,
                 check: { _, hits in hits == expected.value }) { hitsInSet($0.set, $0.keys) }
    }

    // MARK: append. One iteration: 100,000 appends.

    register("Advice, 100,000 appends: no reserveCapacity", configuration(iterations: 200), Lazy { 100_000 },
             check: { _, values in values.count == 100_000 }) { appendCounting($0) }
    register("Advice, 100,000 appends: reserveCapacity first", configuration(iterations: 200), Lazy { 100_000 },
             check: { _, values in values.count == 100_000 }) { appendReserved($0) }

    // MARK: struct vs class. One iteration: sum a field over 100,000 elements.

    let expectedWeight = (0..<100_000).reduce(0) { $0 &+ $1 &* 3 }
    register("Advice, sum 100,000 elements: struct (contiguous)", configuration(), Lazy { makeValues(100_000) },
             check: { _, total in total == expectedWeight }) { totalWeight($0) }
    register("Advice, sum 100,000 elements: final class, var fields", configuration(), Lazy { makeObjects(100_000) },
             check: { _, total in total == expectedWeight }) { totalWeight($0) }
    register("Advice, sum 100,000 elements: final class, let fields", configuration(), Lazy { makeFrozenObjects(100_000) },
             check: { _, total in total == expectedWeight }) { totalWeight($0) }
    register("Advice, sum 100,000 elements: final class, var fields, shuffled", configuration(),
             Lazy { shuffled(makeObjects(100_000)) }, check: { _, total in total == expectedWeight }) { totalWeight($0) }

    // MARK: dynamic vs final calls. One iteration: 100,000 calls, each depending on the last.

    register("Advice, 100,000 method calls: overridden (dynamic)", configuration(),
             Lazy { DoubleStepper() as Stepper }) { runDynamic($0, 100_000) }
    register("Advice, 100,000 method calls: final", configuration(), Lazy { FinalStepper() }) { runFinal($0, 100_000) }

    // MARK: dates. One iteration: 1,000 timestamps.

    let formatter = Lazy { ISO8601DateFormatter() }
    let timestamps = Lazy { () -> [String] in
        let formatter = ISO8601DateFormatter()
        return (0..<1000).map { formatter.string(from: Date(timeIntervalSince1970: Double($0) * 7_919_123.0)) }
    }
    let expectedDates = Lazy { parseWithBytes(timestamps.value) }
    register("Dates, 1,000 timestamps: ISO8601DateFormatter", configuration(iterations: 200), timestamps,
             check: { _, total in total == expectedDates.value }) { parseWithFormatter(formatter.value, $0) }
    register("Dates, 1,000 timestamps: Date.ISO8601FormatStyle", configuration(iterations: 200), timestamps,
             check: { _, total in total == expectedDates.value }) { parseWithFormatStyle($0) }
    register("Dates, 1,000 timestamps: byte parser", configuration(iterations: 200), timestamps,
             check: { _, total in total == expectedDates.value }) { parseWithBytes($0) }

    // MARK: finding bytes. One iteration: count the newlines and commas of 1,000,000+ bytes of text.

    struct Text { var string: String; var bytes: [UInt8] }
    let text = Lazy { () -> Text in
        var csvText = ""
        var state: UInt64 = 7
        while csvText.utf8.count < 1_000_000 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let fields = 3 + Int(state >> 40) % 8
            csvText += (0..<fields).map { "f\($0)v\((state >> UInt64(8 * $0 % 40)) % 10_000)" }.joined(separator: ",") + "\n"
        }
        return Text(string: csvText, bytes: Array(csvText.utf8))
    }
    let expectedCounts = Lazy { () -> DelimiterCounts in
        let bytes = text.value.bytes
        return countStep2(bytes.span)
    }
    let csvConfiguration = configuration(iterations: 200)
    register("CSV 1 MB: split(separator:) twice", csvConfiguration, text,
             check: { _, counts in counts == expectedCounts.value }) { countStep0($0.string) }
    register("CSV 1 MB: utf8 firstIndex(of:)", csvConfiguration, text,
             check: { _, counts in counts == expectedCounts.value }) { countStep1($0.string) }
    register("CSV 1 MB: Span scalar loop", csvConfiguration, text,
             check: { _, counts in counts == expectedCounts.value }) { countStep2($0.bytes.span) }
    register("CSV 1 MB: Span scalar loop, wrapping adds", csvConfiguration, text,
             check: { _, counts in counts == expectedCounts.value }) { countStep2Wrapping($0.bytes.span) }
    register("CSV 1 MB: SIMD16 generic", csvConfiguration, text,
             check: { _, counts in counts == expectedCounts.value }) { countStep3($0.bytes.span) }
    register("CSV 1 MB: Bytes countBytes", csvConfiguration, text,
             check: { _, counts in counts == expectedCounts.value }) { countStep4($0.bytes.span) }

    // MARK: HTTP headers. Iterations are scaled: results are per request head.

    let head = Lazy { Array(sampleRequestHead.utf8) }
    let expectedTotal = Lazy { headersStep0(head.value) }
    let headConfiguration = configuration(scale: .kilo, iterations: 1000)
    register("Headers: String, components, [String: String]", headConfiguration, head,
             check: { _, total in total == expectedTotal.value }) { headersStep0($0) }
    register("Headers: Substrings, [String: Substring]", headConfiguration, head,
             check: { _, total in total == expectedTotal.value }) { headersStep1($0) }
    register("Headers: ranges into the bytes", headConfiguration, head,
             check: { _, total in total == expectedTotal.value }) { headersStep2($0.span) }
    register("Headers: HTTPBytes parser", headConfiguration, head,
             check: { _, total in total == expectedTotal.value }) { headersStep3($0.span) }

    // Versions 0 and 1 cut off after each stage (HeaderStages.swift): the mallocs a stage adds are its row's count
    // minus the row before it. The answers differ from stage to stage, so there is no check.
    let stages0 = ["decode", "split lines", "split at colon", "trim values", "trim names", "lowercase", "dictionary"]
    for (index, stage) in stages0.enumerated() {
        register("Headers stages: version 0, \(index + 1) \(stage)", headConfiguration, head) {
            headersStep0Stages($0, through: index + 1)
        }
    }
    let stages1 = ["decode", "split lines", "find colon", "lowercase", "dictionary"]
    for (index, stage) in stages1.enumerated() {
        register("Headers stages: version 1, \(index + 1) \(stage)", headConfiguration, head) {
            headersStep1Stages($0, through: index + 1)
        }
    }
}
