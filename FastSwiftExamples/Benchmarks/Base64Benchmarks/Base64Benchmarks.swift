import Base64Ladder
import Benchmark
import Bytes
import BytesBase64
import Foundation

// Decoding the same text at two sizes, at every rung of the ladder and with Foundation. 1 MB of decoded output is
// 1,398,104 characters of text; 1 KB is 1,368. Results are per decode; a 1 KB measurement is 1,000 decodes.
//
// Registration makes only names and `Lazy` fixtures; a benchmark's `setup` builds its fixture and checks one result,
// outside the measured closure.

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

struct Fixture {
    var decoded: [UInt8]
    var text: String
    var characters: [UInt8]
    var data: Data
    init(count: Int) {
        // Deterministic pseudo-random bytes.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        decoded = (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 33)
        }
        text = Data(decoded).base64EncodedString()
        characters = Array(text.utf8)
        data = Data(text.utf8)
    }
}

func register(_ name: String, _ configuration: Benchmark.Configuration, _ fixture: Lazy<Fixture>,
              _ decode: @escaping @Sendable (Fixture) -> [UInt8]?) {
    Benchmark(name, configuration: configuration) { benchmark in
        let fixture = fixture.value
        for _ in benchmark.scaledIterations { blackHole(decode(identity(fixture))) }
    } setup: {
        let fixture = fixture.value
        precondition(decode(fixture) == fixture.decoded, "\(name): wrong result")
    }
}

let benchmarks: @Sendable () -> Void = {
    let metrics: [BenchmarkMetric] = [.wallClock, .cpuTotal, .instructions, .cycles, .mallocCountTotal, .throughput]
    let sizes: [(name: String, count: Int, configuration: Benchmark.Configuration)] = [
        ("1 MB", 1_048_576, .init(metrics: metrics, warmupIterations: 3, scalingFactor: .one,
                                  maxDuration: .seconds(2), maxIterations: 200)),
        ("1 KB", 1024, .init(metrics: metrics, warmupIterations: 3, scalingFactor: .kilo,
                             maxDuration: .seconds(2), maxIterations: 1_000)),
    ]
    for (sizeName, count, configuration) in sizes {
        let fixture = Lazy { Fixture(count: count) }

        // What every row pays to allocate and fill the result: the cost no decoder can go below.
        Benchmark("Decode \(sizeName): floor, allocate and fill the output", configuration: configuration) { benchmark in
            for _ in benchmark.scaledIterations {
                blackHole([UInt8](repeating: UInt8(truncatingIfNeeded: identity(count) &+ 1), count: count))
            }
        }

        // Steps 0 to 3 take a String; 4a on take the characters as a Span<UInt8>; Foundation takes Data.
        let strings: [(String, @Sendable (String) -> [UInt8]?)] = [
            ("step 0, Characters and a dictionary", decodeStep0),
            ("step 1, utf8 and a table", decodeStep1),
            ("step 2, allocate once", decodeStep2),
            ("step 3, no lazy global", decodeStep3),
            ("side, 0 with a switch", decodeStep0Switch),
            ("side, 0 with an if chain", decodeStep0If),
            ("side, 0 with a big switch", decodeStep0BigSwitch),
            ("side, 1 with a switch", decodeStep1Switch),
            ("side, 1 with an if chain", decodeStep1If),
            ("side, 1 with a big switch", decodeStep1BigSwitch),
        ]
        for (name, decode) in strings {
            register("Decode \(sizeName): \(name)", configuration, fixture) { decode($0.text) }
        }
        let spans: [(String, @Sendable (Span<UInt8>) -> [UInt8]?)] = [
            ("step 4a, span input", decodeStep4a),
            ("step 4b, groups of 4, checked", decodeStep4b),
            ("step 4c, one check, unchecked loop", decodeStep4c),
            ("step 4d, safe sub-spans", decodeStep4d),
            ("step 5, arithmetic, vectorized", decodeStep5),
            ("step 6, Bytes SIMD", decodeStep6),
            ("side, 4a with a switch", decodeStep4aSwitch),
            ("side, 4a with an if chain", decodeStep4aIf),
            ("side, 4a with a big switch", decodeStep4aBigSwitch),
            ("side, 4c with a switch", decodeStep4cSwitch),
            ("side, 4c with an if chain", decodeStep4cIf),
            ("side, 4c with a big switch", decodeStep4cBigSwitch),
        ]
        for (name, decode) in spans {
            register("Decode \(sizeName): \(name)", configuration, fixture) { decode($0.characters.span) }
        }

        // The same kernel into a buffer made once: step 6 without allocating the result.
        Benchmark("Decode \(sizeName): step 6, into a reused buffer", configuration: configuration) { benchmark in
            let characters = fixture.value.characters
            var output = [UInt8](repeating: 0, count: count)
            for _ in benchmark.scaledIterations {
                let input = identity(characters)
                var span = output.mutableSpan
                var reader = AlignedBytesReader(input.span)
                var writer = AlignedBytesWriter(&span)
                try? Base64.decode(&reader, into: &writer)
            }
        } setup: {
            let fixture = fixture.value
            var output = [UInt8](repeating: 0, count: count)
            var span = output.mutableSpan
            var reader = AlignedBytesReader(fixture.characters.span)
            var writer = AlignedBytesWriter(&span)
            try! Base64.decode(&reader, into: &writer)
            precondition(output == fixture.decoded)
        }
        Benchmark("Decode \(sizeName): Foundation Data(base64Encoded:)", configuration: configuration) { benchmark in
            let data = fixture.value.data
            for _ in benchmark.scaledIterations { blackHole(Data(base64Encoded: identity(data))) }
        }
    }
}
