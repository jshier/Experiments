import Benchmark
import Bytes
import BytesJSON
import BytesJSONMacros
import BytesTestSupport

// Enums whose cases have values, in each of their shapes, and beside each the struct that reads the same text: the difference is what finding the case costs.

/// A message of a feed, about 130 bytes. Its strings are in the `String`s themselves, so that nothing is allocated but the array.
@JSONRecord struct Commit: Equatable {
    var id: Int, branch: String, author: String, additions: Int, deletions: Int, isSigned: Bool, seconds: Double
}

/// The same with the tag among its own members.
@JSONRecord struct TaggedCommit: Equatable {
    var type: String, id: Int, branch: String, author: String, additions: Int, deletions: Int, isSigned: Bool, seconds: Double
}

/// And the text that has it as a content, or as a case's value.
@JSONRecord struct CommitContent: Equatable { var type: String, data: Commit }
@JSONRecord struct CommitCase: Equatable { var commit: Commit }
@JSONRecord struct CommitValue: Equatable { @JSONName("_0") var value: Commit }
@JSONRecord struct CommitCaseValue: Equatable { var commit: CommitValue }

@JSONRecord(tag: "type") enum FeedEvent: Equatable {
    case commit(Commit)
    case comment(id: Int, author: String, lines: Int)
    case deleted(id: Int)
    case ping
}

@JSONRecord(tag: "type", content: "data") enum FeedMessage: Equatable {
    case commit(Commit)
    case comment(id: Int, author: String, lines: Int)
    case deleted(id: Int)
    case ping
}

@JSONRecord enum FeedItem: Equatable {
    case commit(Commit)
    case comment(id: Int, author: String, lines: Int)
    case deleted(id: Int)
    case ping
}

/// Labeled values beside the tag, which is `Commit` without a struct.
@JSONRecord(tag: "type") enum FlatEvent: Equatable {
    case commit(id: Int, branch: String, author: String, additions: Int, deletions: Int, isSigned: Bool, seconds: Double)
    case ping
}

private enum Feed {
    static let count = 1000

    static func commits() -> [Commit] {
        var random = SplitMix64(seed: 9)
        return (0..<count).map { index in
            Commit(id: Int(random.next() % 1_000_000_000), branch: ["main", "release/6.4", "fix-parser"][index % 3], author: ["ada", "grace", "barbara"][Int(random.next() % 3)], additions: Int(random.next() % 5000),
                   deletions: Int(random.next() % 500), isSigned: random.next() & 1 == 0, seconds: Double(random.next() % 1_000_000) / 1000)
        }
    }

    /// The tag first, or after the members.
    static func tagged(last: Bool = false) -> [UInt8] {
        var writer = JSONTextWriter()
        writer.beginArray()
        for commit in commits() {
            writer.beginElement()
            guard last else {
                writer.write(FeedEvent.commit(commit))
                continue
            }
            var object = try! JSONValue(json: commit.json()).object!
            object.append("type", .string("commit"))
            writer.write(JSONValue.object(object))
        }
        writer.endArray()
        return [UInt8](copying: writer.bytes)
    }

    /// Half commits, and the other cases, in no order.
    static func mixed() -> [FeedEvent] {
        var random = SplitMix64(seed: 10)
        return commits().map { commit in
            switch random.next() % 8 {
            case 0..<4: .commit(commit)
            case 4, 5: .comment(id: commit.id, author: commit.author, lines: commit.additions)
            case 6: .deleted(id: commit.id)
            default: .ping
            }
        }
    }
}

func registerEnums(timed: Benchmark.Configuration, gates: Benchmark.Configuration) {
    func parse<Value: JSONReadable & Sendable>(_ label: String, _: Value.Type, _ text: Lazy<[UInt8]>, isValid: @escaping @Sendable ([Value]) -> Bool = { $0.count == Feed.count }) {
        Benchmark("Parse a feed, \(label)", configuration: timed, closure: { (benchmark: Benchmark) in
            let text = text.value
            for _ in benchmark.scaledIterations { blackHole(try! [Value](json: text.span.bytes)) }
        }, setup: { precondition(isValid(try! [Value](json: text.value)), label) })
    }
    func write<Value: JSONWritable & Sendable>(_ label: String, _ values: Lazy<[Value]>) {
        Benchmark("Write a feed, \(label)", configuration: timed, closure: { (benchmark: Benchmark) in
            let values = values.value
            var writer = JSONTextWriter()
            for _ in benchmark.scaledIterations {
                writer.removeAll()
                writer.write(values)
                blackHole(writer.byteCount)
            }
        }, setup: { _ = values.value })
    }
    let commits = Lazy { Feed.commits() }, first = Lazy { Feed.tagged() }, last = Lazy { Feed.tagged(last: true) }
    let messages = Lazy { commits.value.map { FeedMessage.commit($0) } }, items = Lazy { commits.value.map { FeedItem.commit($0) } }
    let messageText = Lazy { messages.value.json() }, itemText = Lazy { items.value.json() }, mixed = Lazy { Feed.mixed() }, mixedText = Lazy { mixed.value.json() }

    parse("tag first: struct without the tag", Commit.self, first) { $0 == commits.value }
    parse("tag first: struct with the tag", TaggedCommit.self, first)
    parse("tag first: enum", FeedEvent.self, first) { $0 == commits.value.map { .commit($0) } }
    parse("tag first: enum with labels", FlatEvent.self, first)
    parse("tag last: struct without the tag", Commit.self, last)
    parse("tag last: enum", FeedEvent.self, last) { $0 == commits.value.map { .commit($0) } }
    parse("tag and content: structs", CommitContent.self, messageText)
    parse("tag and content: enum", FeedMessage.self, messageText) { $0 == messages.value }
    parse("as Codable: structs", CommitCaseValue.self, itemText)
    parse("as Codable: enum", FeedItem.self, itemText) { $0 == items.value }
    parse("mixed: enum", FeedEvent.self, mixedText) { $0 == mixed.value }
    write("structs", commits)
    write("tag first: enum", Lazy { commits.value.map { FeedEvent.commit($0) } })
    write("tag and content: enum", messages)
    write("as Codable: enum", items)
    write("mixed: enum", mixed)

    // A line for each value, in all shapes, with the tag first and last: finding the case allocates nothing, and neither does writing it.
    let lines = Lazy {
        func lines(_ text: [UInt8]) -> [UInt8] {
            var writer = JSONTextWriter()
            for value in try! JSONValue(json: text.span.bytes).array! { writer.writeLine(value) }
            return [UInt8](copying: writer.bytes)
        }
        return [mixedText, last, messageText, itemText].map { lines($0.value) }
    }
    Benchmark("Allocations:JSON_read_enums", configuration: gates, closure: { (benchmark: Benchmark) in
        let lines = lines.value, mixed = lines[0], last = lines[1], messages = lines[2], items = lines[3]
        for _ in benchmark.scaledIterations {
            try! JSONLines.forEach(FeedEvent.self, in: mixed.span.bytes) { blackHole($0) }
            try! JSONLines.forEach(FeedEvent.self, in: last.span.bytes) { blackHole($0) }
            try! JSONLines.forEach(FeedMessage.self, in: messages.span.bytes) { blackHole($0) }
            try! JSONLines.forEach(FeedItem.self, in: items.span.bytes) { blackHole($0) }
        }
    }, setup: { _ = lines.value })
    nonisolated(unsafe) var writer = JSONTextWriter()
    Benchmark("Allocations:JSON_write_enums", configuration: gates, closure: { (benchmark: Benchmark) in
        let events = mixed.value, messages = messages.value, items = items.value
        for _ in benchmark.scaledIterations {
            writer.removeAll()
            writer.write(events)
            writer.write(messages)
            writer.write(items)
        }
    }, setup: {
        writer.write(mixed.value)
        writer.write(messages.value)
        writer.write(items.value)
    })
}
