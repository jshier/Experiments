import Benchmark
import Bytes
import BytesBenchmarking
import BytesJSON
import BytesTestSupport
import Foundation

#if !canImport(Darwin)
/// Linux's Foundation has no pools: its objects are counted as Swift's are.
@inline(__always)
private func autoreleasepool<Result>(invoking body: () throws -> Result) rethrows -> Result { try body() }
#endif

// MARK: - Fixtures

/// A text, its value, and how many times an iteration reads or writes it, so that one takes long enough to time.
struct Fixture: Sendable {
    let text: [UInt8]
    let data: Data
    let value: JSONValue
    let repetitions: Int

    /// - Parameter bytesPerIteration: What an iteration reads, at least one text of it.
    init(_ text: String, bytesPerIteration: Int = 256 << 10) {
        let bytes = Array(text.utf8)
        self.text = bytes
        data = Data(bytes)
        // The fixture is JSON: `Texts` writes it, and the setup compares it with JSONSerialization's reading.
        value = try! JSONValue(json: bytes.span.bytes)
        repetitions = max(1, bytesPerIteration / bytes.count)
    }

    /// Foundation's reading of the same text.
    var reference: Any { try! JSONSerialization.jsonObject(with: data) }
}

/// The texts, always the same: from seeds.
enum Texts {
    /// An object with names, short strings, numbers, and words, of about as many bytes.
    static func records(byteCount: Int) -> [UInt8] {
        var text = "{\"id\":12345,\"name\":\"Ada Lovelace\"", index = 0
        while text.utf8.count < byteCount - 30 {
            text += ",\"k\(index)\":[\"v\(index * 7919 % 1000)\",\(index * 31),true]"
            index += 1
        }
        return Array((text + "}").utf8)
    }

    /// What iperf3's server tells its client at the end of a test: about 300 bytes, the module's usual message.
    static let small = """
    {"cpu_util_total":12.034517,"cpu_util_user":0.918273,"cpu_util_system":11.116244,"sender_has_retransmits":1,"congestion_used":"cubic",\
    "streams":[{"id":1,"bytes":11745624064,"retransmits":12,"jitter":0,"errors":0,"omitted_errors":0,"packets":0,"omitted_packets":0,\
    "start_time":0,"end_time":10.000453}]}
    """

    /// A report's intervals as cJSON lays them out: 8 KB, a third of it blanks.
    static func medium() -> String {
        var random = SplitMix64(seed: 8)
        var text = "{\n\t\"intervals\":\t["
        for index in 0..<25 {
            if index > 0 { text += ", " }
            text += "{\n\t\t\t\"streams\":\t[{\n"
            let bytes = random.next() % 10_000_000_000, rate = Double(random.next() % 1_000_000_000_000) / 1000
            for (name, value) in [("socket", "5"), ("start", "\(index).000\(random.next() % 900 + 100)"), ("end", "\(index + 1).000\(random.next() % 900 + 100)"),
                                  ("seconds", "1.000\(random.next() % 900 + 100)"), ("bytes", "\(bytes)"), ("bits_per_second", "\(rate)"),
                                  ("retransmits", "\(random.next() % 20)"), ("snd_cwnd", "\(random.next() % 5_000_000)"), ("rtt", "\(random.next() % 9000)"),
                                  ("congestion", "\"cubic\""), ("omitted", "false")] {
                text += "\t\t\t\t\t\"\(name)\":\t\(value),\n"
            }
            text += "\t\t\t\t\t\"sender\":\ttrue\n\t\t\t\t}]\n\t\t}"
        }
        return text + "]\n}"
    }

    private static let words = ["the", "network", "of", "streams", "and", "packets", "is", "measured", "with", "a", "clock", "that", "never", "stops", "naïve", "日本語", "😀", "über"]

    private static func sentence(_ count: Int, escapes: Bool, _ random: inout SplitMix64) -> String {
        var text = ""
        for index in 0..<count {
            if index > 0 { text += escapes && random.next() % 24 == 0 ? "\\n" : " " }
            // (One word in 16 may not be ASCII.)
            let word = words[Int(random.next() % (random.next() % 16 == 0 ? 18 : 14))]
            text += escapes && random.next() % 24 == 0 ? "\\\"\(word)\\\"" : word
        }
        return text
    }

    /// Posts with their authors, as an API returns them: 1.2 MB of short names, integers, text, and flags.
    static func posts() -> String {
        var random = SplitMix64(seed: 1)
        var text = "["
        for index in 0..<2000 {
            if index > 0 { text += "," }
            text += """
            {"created_at":"Thu Dec 24 \(10 + random.next() % 10):\(10 + random.next() % 50):\(10 + random.next() % 50) +0000 2026","id":\(random.next() >> 2),\
            "text":"\(sentence(12, escapes: true, &random))","truncated":false,"in_reply_to_user_id":null,"user":{"id":\(random.next() % 3_000_000_000),\
            "name":"\(sentence(2, escapes: false, &random))","screen_name":"user_\(random.next() % 1_000_000)","followers_count":\(random.next() % 100_000),\
            "friends_count":\(random.next() % 2000),"verified":\(random.next() & 1 == 0),"profile_image_url":"https:\\/\\/images.example.com\\/\(random.next())_normal.png"},\
            "entities":{"hashtags":[],"urls":[{"url":"http://t.example/\(random.next() % 1_000_000)","indices":[\(random.next() % 50),\(50 + random.next() % 90)]}]},\
            "retweet_count":\(random.next() % 1000),"favorited":false,"lang":"en"}
            """
        }
        return text + "]"
    }

    /// Pairs of coordinates, half of them with every digit a `Double` has: 1.4 MB.
    static func numbers() -> String {
        var random = SplitMix64(seed: 2)
        var text = #"{"type":"Polygon","coordinates":["#
        for index in 0..<40000 {
            if index > 0 { text += "," }
            let long = index & 1 == 0
            let x = Double.random(in: -180..<180, using: &random), y = Double.random(in: -90..<90, using: &random)
            text += long ? "[\(x),\(y)]" : "[\((x * 1e6).rounded() / 1e6),\(Int(y * 1e4))]"
        }
        return text + "]}"
    }

    /// Paragraphs: 1.4 MB, a few escapes and letters that aren't ASCII in each.
    static func strings() -> String {
        var random = SplitMix64(seed: 3)
        var text = "["
        for index in 0..<2000 {
            if index > 0 { text += "," }
            text += "\"\(sentence(120, escapes: true, &random))\""
        }
        return text + "]"
    }
}

/// A value taken apart into what a writer of known types has at hand: its strings and numbers, and what's between them as bytes that are known beforehand.
struct Pieces {
    enum Kind { case known, string, integer, double }

    private var kinds: [(kind: Kind, start: Int, end: Int, bits: UInt64)] = []
    private var bytes: [UInt8] = []

    init(_ value: JSONValue) {
        add(value)
        // Neighbours that are known beforehand are one: `,"name":`.
        var joined: [(kind: Kind, start: Int, end: Int, bits: UInt64)] = []
        for piece in kinds {
            if let last = joined.last, last.kind == .known, piece.kind == .known { joined[joined.count - 1].end = piece.end } else { joined.append(piece) }
        }
        kinds = joined
    }

    private mutating func add(_ text: some Collection<UInt8>, _ kind: Kind = .known) {
        let start = bytes.count
        bytes += text
        kinds.append((kind, start, bytes.count, 0))
    }

    private mutating func add(_ value: JSONValue) {
        switch value {
        case .null, .bool: add(value.json())
        case let .integer(number): kinds.append((.integer, 0, 0, UInt64(bitPattern: number)))
        case let .double(number): kinds.append((.double, 0, 0, number.bitPattern))
        case let .string(text):
            add("\"".utf8)
            add(text.utf8, .string)
            add("\"".utf8)
        case let .array(elements):
            add("[".utf8)
            for (index, element) in elements.enumerated() {
                if index > 0 { add(",".utf8) }
                add(element)
            }
            add("]".utf8)
        case let .object(object):
            add("{".utf8)
            for (index, member) in object.members.enumerated() {
                if index > 0 { add(",".utf8) }
                add(JSONValue.string(member.name).json())
                add(":".utf8)
                add(member.value)
            }
            add("}".utf8)
        }
    }

    func write(to output: inout [UInt8]) {
        let bytes = bytes.span.bytes
        for piece in kinds {
            switch piece.kind {
            case .known: output.append(copying: bytes.extracting(piece.start..<piece.end))
            case .string: output.append(jsonEscaping: bytes.extracting(piece.start..<piece.end))
            case .integer: output.append(asciiDecimal: Int(Int64(bitPattern: piece.bits)))
            case .double: output.append(JSONValue.double(Double(bitPattern: piece.bits)))
            }
        }
    }
}

/// Each text's fixture, made in the setup of the benchmarks that use it.
let fixtures: [(label: String, fixture: Lazy<Fixture>)] = [
    ("300 B", Lazy { Fixture(Texts.small) }),
    ("8 KB", Lazy { Fixture(Texts.medium()) }),
    ("posts", Lazy { Fixture(Texts.posts()) }),
    ("numbers", Lazy { Fixture(Texts.numbers()) }),
    ("strings", Lazy { Fixture(Texts.strings()) }),
]

/// Reads all of a value: its strings' lengths and its numbers.
func walk(_ view: borrowing JSONView) -> Double {
    var total = 0.0
    switch view.kind {
    case .array:
        var elements = view.elements
        while let element = elements.next() { total += walk(element) }
    case .object:
        var members = view.members
        while let member = members.next() { total += walk(member.name) + walk(member.value) }
    case .string: total = Double(view.utf8Count ?? 0)
    case .number: total = view.double ?? 0
    case .bool, .null: total = 1
    }
    return total
}

/// (Functions, not the closures themselves: a view can't depend on a variable that's captured.)
func walk(_ text: RawSpan, with reader: inout JSONReader) -> Double { walk(try! reader.read(text)) }

func find(_ text: RawSpan, with reader: inout JSONReader) { blackHole(try! reader.read(text).kind) }

/// Takes any value, checked, and keeps nothing.
struct Nothing: JSONReadable {
    static func read(from scanner: inout JSONScanner) -> Nothing? { scanner.skipValue() ? Nothing() : nil }
}

private let lineFeed: [UInt8] = [0x0A]

func walk(lines count: Int, from stream: inout JSONStream) -> Double {
    let fixture = fixtures[0].fixture.value
    var total = 0.0
    for _ in 0..<count {
        stream.append(fixture.text.span.bytes)
        stream.append(lineFeed.span.bytes)
        while let line = try! stream.next() { total += walk(line) }
    }
    return total
}

// MARK: - Benchmarks

let benchmarks: @Sendable () -> Void = {
    // An iteration reads or writes 256 KB, or a whole large text (1 MB and more): megabytes per second are the text's size times its repetitions, times the
    // throughput (301 and 8,146 bytes, 1.10, 1.20, and 1.38 MB).
    let timed = Benchmark.Configuration(metrics: [.wallClock, .instructions, .cycles, .throughput], warmupIterations: 2, scalingFactor: .one, maxDuration: .milliseconds(500), maxIterations: 100)
    for (label, lazy) in fixtures {
        Benchmark("Parse \(label): BytesJSON", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    blackHole(try! JSONValue(json: fixture.text.span.bytes))
                }
            }
        }, setup: {
            let fixture = lazy.value
            // As Foundation reads it: its own writing of both, names sorted.
            let written = try JSONSerialization.jsonObject(with: Data(fixture.value.json()))
            precondition((written as! NSObject).isEqual(fixture.reference), "\(label): read otherwise than JSONSerialization does")
        })
        // The reader without the index, which says what's wrong with a text: the module's first form.
        Benchmark("Parse \(label): byte by byte", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    blackHole(try! JSONValue(scanning: fixture.text.span.bytes, maximumDepth: 128, maximumValueCount: .max, invalidText: .rejected))
                }
            }
        }, setup: { _ = lazy.value })
        Benchmark("Parse \(label): JSONSerialization", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    autoreleasepool { blackHole(fixture.reference) }
                }
            }
        }, setup: { _ = lazy.value })
        Benchmark("Write \(label): BytesJSON", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    blackHole(fixture.value.json())
                }
            }
        }, setup: { _ = lazy.value })
        Benchmark("Write \(label): JSONSerialization", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            let object = fixture.reference
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    autoreleasepool { blackHole(try! JSONSerialization.data(withJSONObject: object)) }
                }
            }
        }, setup: { _ = lazy.value })
    }
    // The parts of reading and writing, one at a time: the most that reading into types, or writing from them, could reach. Reading: the check for UTF-8 alone, the
    // text checked, and its values found (`JSONReader`), without making any. Writing: strings and numbers with what's between them known
    // beforehand, to an array that has the room.
    for (label, lazy) in fixtures {
        for (stage, body) in [
            ("UTF-8", { @Sendable (text: RawSpan) in blackHole(UTF8Span(validating: text) != nil) }),
            ("validated", { @Sendable (text: RawSpan) in try! JSONReader.validate(text) }),
            ("found", { @Sendable (text: RawSpan) in
                var reader = JSONReader()
                blackHole(try! reader.read(text).kind)
            }),
        ] as [(String, @Sendable (RawSpan) -> Void)] {
            Benchmark("Parse \(label): \(stage)", configuration: timed, closure: { (benchmark: Benchmark) in
                let fixture = lazy.value
                for _ in benchmark.scaledIterations {
                    for _ in 0..<fixture.repetitions { body(fixture.text.span.bytes) }
                }
            }, setup: { _ = lazy.value })
        }
        let pieces = Lazy { Pieces(lazy.value.value) }
        Benchmark("Write \(label): pieces", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value, pieces = pieces.value
            var output: [UInt8] = []
            output.reserveCapacity(fixture.text.count * 2)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    output.removeAll(keepingCapacity: true)
                    pieces.write(to: &output)
                    blackHole(output)
                }
            }
        }, setup: {
            var output: [UInt8] = []
            pieces.value.write(to: &output)
            precondition(output == lazy.value.value.json(), "\(label): the pieces are another text")
        })
    }
    // Small texts, 256 KB of each: found by a reader that's kept, and gone past, as a type does with a member it doesn't have. (Texts of 256 bytes and more are read another way.)
    for count in [80, 120, 250, 280, 600, 1000] {
        let lazy = Lazy { Texts.records(byteCount: count) }
        Benchmark("Find \(count) B: BytesJSON", configuration: timed, closure: { (benchmark: Benchmark) in
            let text = lazy.value, repetitions = 262_144 / count
            var reader = JSONReader()
            for _ in benchmark.scaledIterations {
                for _ in 0..<repetitions { find(text.span.bytes, with: &reader) }
            }
        }, setup: { _ = lazy.value })
        Benchmark("Go past \(count) B: BytesJSON", configuration: timed, closure: { (benchmark: Benchmark) in
            let text = lazy.value, repetitions = 262_144 / count
            for _ in benchmark.scaledIterations {
                for _ in 0..<repetitions { blackHole(try! Nothing(json: text.span.bytes)) }
            }
        }, setup: { _ = lazy.value })
    }
    // What a message costs in allocations: its arrays, each once at its size, the two stacks they are read on, and strings past 15 bytes. Growing arrays an
    // element at a time took more for each. (No spaces in the names: ordo-one/benchmark#373.)
    let gates = Benchmark.Configuration(
        metrics: [.mallocCountTotal], warmupIterations: 1, maxIterations: 10,
        thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])]
    )
    for (name, index) in [("300_B", 0), ("8_KB", 1)] {
        let lazy = fixtures[index].fixture
        Benchmark("Allocations:JSON_parse_\(name)", configuration: gates, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                blackHole(try! JSONValue(json: fixture.text.span.bytes))
            }
        }, setup: { _ = lazy.value })
    }
    // Read where it is, by a reader that has read it before, and lines from a stream that has: nothing.
    nonisolated(unsafe) var reader = JSONReader()
    Benchmark("Allocations:JSON_read_in_place", configuration: gates, closure: { (benchmark: Benchmark) in
        let fixture = fixtures[1].fixture.value
        for _ in benchmark.scaledIterations {
            blackHole(walk(fixture.text.span.bytes, with: &reader))
        }
    }, setup: {
        // (By a variable: a span can't borrow what a getter returns.)
        let fixture = fixtures[1].fixture.value
        _ = walk(fixture.text.span.bytes, with: &reader)
    })
    nonisolated(unsafe) var stream = JSONStream(.lines)
    Benchmark("Allocations:JSON_lines", configuration: gates, closure: { (benchmark: Benchmark) in
        for _ in benchmark.scaledIterations { blackHole(walk(lines: 10, from: &stream)) }
    }, setup: { _ = walk(lines: 10, from: &stream) })
    // Escaping into an array with room for it.
    nonisolated(unsafe) var output: [UInt8] = []
    let text = Array(String(repeating: "a line of text, \"quoted\"\n", count: 100).utf8)
    Benchmark("Allocations:JSON_escape", configuration: gates, closure: { (benchmark: Benchmark) in
        for _ in benchmark.scaledIterations {
            output.removeAll(keepingCapacity: true)
            output.append(jsonEscaping: text.span.bytes)
        }
    }, setup: { output.reserveCapacity(text.count * 2) })
    registerTypes(timed: timed, gates: gates)
    registerEnums(timed: timed, gates: gates)
    BenchmarkLimit.enforce()
}
