import Benchmark
import Bytes
import BytesJSON
import BytesJSONAsync
import BytesJSONMacros
import BytesTestSupport

// Types read from the text and written to it without anything in between, and all that's in a text visited.

/// `Texts.posts()`, all of its members.
@JSONRecord(names: .snakeCase) struct Post: Equatable, Encodable {
    var createdAt: String, id: Int, text: String, truncated: Bool
    var inReplyToUserID: Int?
    var user: Author, entities: Entities, retweetCount: Int, favorited: Bool, lang: String
}

@JSONRecord(names: .snakeCase) struct Author: Equatable, Encodable {
    var id: Int, name: String, screenName: String, followersCount: Int, friendsCount: Int, verified: Bool, profileImageURL: String
}

@JSONRecord struct Entities: Equatable, Encodable {
    var hashtags: [String], urls: [Link]
}

@JSONRecord struct Link: Equatable, Encodable {
    var url: String, indices: [Int]
}

/// `Texts.numbers()`.
@JSONRecord struct Polygon: Equatable {
    var type: String, coordinates: [[Double]]
}

/// `Texts.small`, without the strings, which would be one allocation each if they were longer.
@JSONRecord(names: .snakeCase) struct Report: Equatable {
    var cpuUtilTotal: Double, cpuUtilUser: Double, cpuUtilSystem: Double, senderHasRetransmits: Int, congestionUsed: String
}

/// Reads every name, string, and number as they come: what `walk(_:)` does over a document.
struct Walk: JSONVisitor {
    var total = 0.0

    @inline(always) mutating func visitNull() { total += 1 }
    @inline(always) mutating func visit(_: Bool) { total += 1 }
    @inline(always) mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner) { total += scanner.double(number) }
    @inline(always) mutating func visit(_ string: JSONStringToken, in _: borrowing JSONScanner) { total += Double(string.utf8Count) }
    @inline(always) mutating func visitName(_ name: JSONStringToken, in _: borrowing JSONScanner) { total += Double(name.utf8Count) }
}

func visited(_ text: RawSpan) -> Double {
    var walk = Walk()
    try! walk.visit(text)
    return walk.total
}

/// A type's rows: read from a fixture's text, and written to a writer that's kept.
private func register<Value: JSONReadable & JSONWritable & Equatable & Sendable>(_: Value.Type, _ index: Int, _ timed: Benchmark.Configuration) {
    let (label, lazy) = fixtures[index]
    Benchmark("Parse \(label): @JSONRecord", configuration: timed, closure: { (benchmark: Benchmark) in
        let fixture = lazy.value
        for _ in benchmark.scaledIterations {
            for _ in 0..<fixture.repetitions { blackHole(try! Value(json: fixture.text.span.bytes)) }
        }
    }, setup: { _ = lazy.value })
    let value = Lazy { try! Value(json: lazy.value.text) }
    Benchmark("Write \(label): @JSONRecord", configuration: timed, closure: { (benchmark: Benchmark) in
        let value = value.value, repetitions = lazy.value.repetitions
        var writer = JSONTextWriter()
        for _ in benchmark.scaledIterations {
            for _ in 0..<repetitions {
                writer.removeAll()
                writer.write(value)
                blackHole(writer.byteCount)
            }
        }
    }, setup: { precondition(try! Value(json: value.value.json()) == value.value, "\(label): written otherwise than it's read") })
}

func registerTypes(timed: Benchmark.Configuration, gates: Benchmark.Configuration) {
    for (label, lazy) in fixtures {
        Benchmark("Parse \(label): JSONVisitor", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions { blackHole(visited(fixture.text.span.bytes)) }
            }
        }, setup: { _ = lazy.value })
        Benchmark("Write \(label): JSONTextWriter", configuration: timed, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            var writer = JSONTextWriter()
            for _ in benchmark.scaledIterations {
                for _ in 0..<fixture.repetitions {
                    writer.removeAll()
                    writer.write(fixture.value)
                    blackHole(writer.byteCount)
                }
            }
        }, setup: { _ = lazy.value })
    }
    register(Report.self, 0, timed)
    register([Post].self, 2, timed)
    register(Polygon.self, 3, timed)

    // The same posts by way of `Encodable`, to a writer that's kept.
    let posts = Lazy { try! [Post](json: fixtures[2].fixture.value.text) }
    Benchmark("Write \(fixtures[2].label): JSONTextEncoder", configuration: timed, closure: { (benchmark: Benchmark) in
        let posts = posts.value, encoder = JSONTextEncoder()
        var writer = JSONTextWriter()
        for _ in benchmark.scaledIterations {
            writer.removeAll()
            try! encoder.encode(posts, into: &writer)
            blackHole(writer.byteCount)
        }
    }, setup: {
        let text = try! JSONTextEncoder().encode(posts.value)
        precondition(try! JSONValue(json: text.span.bytes).array?.count == posts.value.count)
    })

    // The posts as lines, eight times: 9.5 MB.
    let lines = Lazy { () -> [UInt8] in
        var writer = JSONTextWriter()
        for _ in 0..<8 {
            for post in fixtures[2].fixture.value.value.array ?? [] {
                writer.writeLine(post)
            }
        }
        return [UInt8](copying: writer.bytes)
    }
    let few = Benchmark.Configuration(metrics: [.wallClock, .instructions, .cycles, .throughput], warmupIterations: 1, scalingFactor: .one, maxDuration: .milliseconds(500), maxIterations: 20)
    Benchmark("Lines: @JSONRecord", configuration: few, closure: { (benchmark: Benchmark) in
        let lines = lines.value
        for _ in benchmark.scaledIterations { blackHole(try! JSONLines.read(Post.self, from: lines.span.bytes)) }
    }, setup: { _ = lines.value })
    Benchmark("Lines: @JSONRecord, all cores", configuration: few, closure: { (benchmark: Benchmark) async in
        let lines = lines.value
        for _ in benchmark.scaledIterations { await blackHole(try! JSONLines.readConcurrently(Post.self, from: lines)) }
    }, setup: { _ = lines.value })

    // Nothing is allocated to visit a text, or to write to a writer that has the room: not for types, values, or lines.
    Benchmark("Allocations:JSON_visit", configuration: gates, closure: { (benchmark: Benchmark) in
        let fixture = fixtures[1].fixture.value
        for _ in benchmark.scaledIterations { blackHole(visited(fixture.text.span.bytes)) }
    }, setup: { _ = fixtures[1].fixture.value })
    nonisolated(unsafe) var writer = JSONTextWriter()
    for (name, index) in [("300_B", 0), ("posts", 2)] {
        let lazy = fixtures[index].fixture
        Benchmark("Allocations:JSON_write_\(name)", configuration: gates, closure: { (benchmark: Benchmark) in
            let fixture = lazy.value
            for _ in benchmark.scaledIterations {
                writer.removeAll()
                writer.write(fixture.value)
            }
        }, setup: { writer.write(lazy.value.value) })
    }
    Benchmark("Allocations:JSON_write_record", configuration: gates, closure: { (benchmark: Benchmark) in
        let posts = posts.value
        for _ in benchmark.scaledIterations {
            writer.removeAll()
            writer.write(posts)
        }
    }, setup: { writer.write(posts.value) })
    // A request's body, one post: what the encoder keeps, a box for each keyed container, and the text's copy.
    Benchmark("Allocations:JSON_encode_post", configuration: gates, closure: { (benchmark: Benchmark) in
        let post = posts.value[0], encoder = JSONTextEncoder()
        for _ in benchmark.scaledIterations { blackHole(try! encoder.encode(post)) }
    }, setup: { _ = posts.value })
    // Many, to a writer that has the room: the boxes, and a few times more room for the records.
    Benchmark("Allocations:JSON_encode_posts", configuration: gates, closure: { (benchmark: Benchmark) in
        let posts = posts.value, encoder = JSONTextEncoder()
        for _ in benchmark.scaledIterations {
            writer.removeAll()
            try! encoder.encode(posts, into: &writer)
        }
    }, setup: { try! JSONTextEncoder().encode(posts.value, into: &writer) })
    Benchmark("Allocations:JSON_read_record", configuration: gates, closure: { (benchmark: Benchmark) in
        let fixture = fixtures[0].fixture.value
        for _ in benchmark.scaledIterations { blackHole(try! Report(json: fixture.text.span.bytes)) }
    }, setup: { _ = fixtures[0].fixture.value })
    // A long array's memory grows to twice its size: a few times, not with every kilobyte.
    let long = Lazy { (0..<100_000).map { $0 % 1000 }.json() }
    Benchmark("Allocations:JSON_read_long_array", configuration: gates, closure: { (benchmark: Benchmark) in
        let text = long.value
        for _ in benchmark.scaledIterations { blackHole(try! [Int](json: text)) }
    }, setup: { _ = long.value })
    Benchmark("Allocations:JSON_check_lines", configuration: gates, closure: { (benchmark: Benchmark) in
        let lines = lines.value
        for _ in benchmark.scaledIterations { try! JSONLines.forEach(JSONChecked.self, in: lines.span.bytes) { blackHole($0) } }
    }, setup: { _ = lines.value })
}
