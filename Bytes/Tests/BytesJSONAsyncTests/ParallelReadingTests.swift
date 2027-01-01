import BytesAsync
import BytesJSON
import BytesJSONAsync
import BytesTesting
import BytesTestSupport
import Testing

/// Texts read in parts against the same read from their start: the same values, and the same errors.
@Suite struct ParallelReadingTests {
    private static let resources = SystemResources(coreLevels: [.init(.performance, count: 4)], memory: 8 << 30)

    /// Elements of all lengths, some longer than a part, with brackets, commas, quotes, backslashes, and line feeds in their strings.
    private static func elements(_ count: Int, seed: UInt64) -> [JSONValue] {
        var random = SplitMix64(seed: seed)
        let pieces = ["[", "]", "{", "}", ",", "\"", "\\", "\n", "é", "😀", "a", "text ", "\\\\\"", "],["]
        return (0..<count).map { index in
            let length = index % 997 == 5 ? 40000 : Int(random.next() % 40)
            let text = (0..<length).map { _ in pieces[Int(random.next() % UInt64(pieces.count))] }.joined()
            return index % 3 == 0 ? [.string(text), [.integer(Int64(index)), [:]]] : [text: .integer(Int64(index)), "b": [[], .string(text)]]
        }
    }

    private static func joined(_ values: [JSONValue], _ separator: String) -> String { values.map { String(decoding: $0.json(), as: UTF8.self) }.joined(separator: separator) }

    /// Every core up to 16, and then the performance cores.
    @Test(arguments: [(1, 0, 1), (4, 4, 8), (8, 2, 10), (12, 4, 16), (12, 8, 16), (24, 8, 24)]) func workersOfAMachine(performance: Int, efficiency: Int, workers: Int) {
        let levels = [SystemResources.CoreLevel(.performance, count: performance)] + (efficiency > 0 ? [.init(.efficiency, count: efficiency)] : [])
        #expect(_ParallelParts<Int>.workers(SystemResources(coreLevels: levels, memory: 8 << 30)) == workers)
    }

    @Test(.ownThreads(timeLimit: .minutes(2))) func `lines and arrays`() async throws { try await Self.compare(count: 2500, seed: 0) }

    /// `count` values, as lines and as an array.
    static func compare(count: Int, seed: UInt64) async throws {
        let values = Self.elements(count, seed: seed)
        let lines = Array(Self.joined(values, "\n").utf8), array = Array(("  [" + Self.joined(values, " , ") + " ]\n").utf8)
        #expect(_ParallelParts<Int>.count(forByteCount: lines.count, Self.resources) > 4)
        #expect(try await JSONLines.readConcurrently(JSONValue.self, from: lines, resources: Self.resources) == values)
        #expect(try await [JSONValue](concurrentlyReading: array, resources: Self.resources) == values)
    }

    /// Numbers, words, and strings, which no bracket ends.
    @Test(.ownThreads(timeLimit: .minutes(2))) func scalars() async throws {
        let numbers = (0..<40000).map { Double($0) / 7 }, strings = (0..<50000).map { "\($0),\"" }
        #expect(try await [Double](concurrentlyReading: numbers.json(), resources: Self.resources) == numbers)
        #expect(try await [String](concurrentlyReading: strings.json(), resources: Self.resources) == strings)
        #expect(try await [Bool?](concurrentlyReading: [Bool?](repeating: nil, count: 100_000).json(), resources: Self.resources).count == 100_000)
    }

    /// One byte changed at many places: read alike, or refused alike.
    @Test(.ownThreads(timeLimit: .minutes(2))) func `what's wrong`() async { await Self.compare(changes: 3, seed: 9) }

    static func compare(changes: Int, seed: UInt64) async {
        let values = Self.elements(1000, seed: seed)
        let lines = Array(Self.joined(values, "\n").utf8), array = Array(("[" + Self.joined(values, ",") + "]").utf8)
        #expect(_ParallelParts<Int>.count(forByteCount: lines.count, Self.resources) > 1)
        var random = SplitMix64(seed: seed)
        for _ in 0..<changes {
            let place = Int(random.next() % UInt64(lines.count)), byte = [UInt8(ascii: "\""), UInt8(ascii: "]"), UInt8(ascii: ","), UInt8(ascii: "\\"), 0xFF, UInt8(ascii: "\n")][Int(random.next() % 6)]
            var lines = lines, array = array
            lines[place] = byte
            array[place] = byte
            let (first, second) = (lines, array)
            await Self.check { () throws(JSONReadingError) in try JSONLines.read(JSONValue.self, from: first.span.bytes) } is: { () async throws(JSONReadingError) in
                try await JSONLines.readConcurrently(JSONValue.self, from: first, resources: Self.resources)
            }
            await Self.check { () throws(JSONReadingError) in try [JSONValue](json: second) } is: { () async throws(JSONReadingError) in
                try await [JSONValue](concurrentlyReading: second, resources: Self.resources)
            }
        }
        // Too deep by one, in the last part only.
        let deep = Array(("[" + Self.joined(values, ",") + ",[[[[1]]]]]").utf8)
        await #expect(throws: JSONReadingError.self) { try await [JSONValue](concurrentlyReading: deep, maximumDepth: 4, resources: Self.resources) }
        // Not an array, and nothing.
        for text in ["{}", "", "[", "1"] { await #expect(throws: JSONReadingError.self) { try await [Int](concurrentlyReading: Array(text.utf8), resources: Self.resources) } }
    }

    fileprivate static func check(_ whole: () throws(JSONReadingError) -> [JSONValue], is parts: () async throws(JSONReadingError) -> [JSONValue]) async {
        let expected = Result { () throws(JSONReadingError) in try whole() }
        do throws(JSONReadingError) {
            let values = try await parts()
            #expect(try values == expected.get())
        } catch {
            guard case let .failure(other) = expected else { return #expect(Bool(false), "\(error), and read from the start") }
            #expect(error == other)
        }
    }
}

@Suite(.bulk) struct ParallelReadingBulkTests {
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: 1..<5) func `lines and arrays`(_ seed: UInt64) async throws { try await ParallelReadingTests.compare(count: 20000, seed: seed) }

    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: 1..<5) func `what's wrong`(_ seed: UInt64) async { await ParallelReadingTests.compare(changes: 100, seed: seed) }
}
