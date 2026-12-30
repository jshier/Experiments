import Bytes
import BytesJSON
import BytesJSONMacros
import BytesTestSupport
import FuzzCore

/// JSON: a text's index, its value, and records, all of which accept the same texts; what's written of a value is read as that value.
enum JSONTargets {
    static let targets: [FuzzTarget] = [json("json", valueSeeds, values), json("json-records", recordSeeds, records), json("json-stream", streamSeeds, streams)]

    private static func json(_ name: String, _ seeds: @escaping @Sendable () -> [[UInt8]], _ body: @escaping @Sendable (RawSpan) -> FuzzOutcome) -> FuzzTarget {
        var target = FuzzTarget(name, seeds: seeds) { _ in body }
        target.maximumInputByteCount = 8 << 10
        target.dictionary = [
            "null", "true", "false", "{}", "[]", "\"\"", "\\u0000", "\\uD83D\\uDE00", "\\uD800", "\\\\", "\\\"", "1e308", "1e-400", "-0", "0.1", "18446744073709551616", "\u{FEFF}", "\u{E9}",
            "\"type\":", "\"data\":", "\"moved\"", "\"push\"", ",", ":", "[", "]", "{", "}", "\n",
        ].map { Array($0.utf8) }
        return target
    }

    // MARK: Values

    @Sendable private static func values(_ text: RawSpan) -> FuzzOutcome {
        let depth = 100
        let value = try? JSONValue(json: text, maximumDepth: depth)
        do throws(BytesError) { try JSONReader.validate(text, maximumDepth: depth) } catch {
            // (Which of two mistakes comes first is each reader's own.)
            if value != nil { return .wrong("validate refuses (\(error)) what JSONValue reads") }
            return .fine(outputByteCount: 0)
        }
        guard let value else { return .wrong("JSONValue refuses what validate accepts") }
        var reader = JSONReader(maximumDepth: depth)
        do throws(BytesError) {
            let view = try reader.read(text)
            if view.value != value { return .wrong("the index's value is another") }
        } catch {
            return .wrong("the index refuses (\(error)) what JSONValue reads")
        }
        var total = 0
        for style in [JSONValue.Style.compact, .indented] {
            let written = value.json(style)
            total += written.count
            guard let again = try? JSONValue(json: written.span.bytes, maximumDepth: depth) else { return .wrong("\(style): what's written can't be read") }
            if !isSame(again, value) { return .wrong("\(style): what's written is read as another value") }
            if again.json(style) != written { return .wrong("\(style): written again, it's another text") }
        }
        return .fine(outputByteCount: total * 8)
    }

    /// `a`, read from what was written of `b`, is the same but for whole numbers, which are written without a point, and then read as integers.
    private static func isSame(_ a: JSONValue, _ b: JSONValue) -> Bool {
        switch (a, b) {
        case let (.integer(a), .double(b)): Double(a) == b
        // (A number too large for `Double` is read as an infinity, and that's written as `null`.)
        case let (.null, .double(b)): b.isInfinite
        case let (.array(a), .array(b)): a.count == b.count && zip(a, b).allSatisfy(isSame)
        case let (.object(a), .object(b)): a.members.count == b.members.count && zip(a.members, b.members).allSatisfy { $0.name == $1.name && isSame($0.value, $1.value) }
        default: a == b
        }
    }

    // MARK: Records

    @Sendable private static func records(_ text: RawSpan) -> FuzzOutcome {
        let isJSON = (try? JSONReader.validate(text, maximumDepth: 128)) != nil
        let outcomes = [
            check(Everything.self, text, isJSON), check(Shape.self, text, isJSON), check(Tagged.self, text, isJSON), check(StrictTagged.self, text, isJSON), check(Adjacent.self, text, isJSON),
            check(Open.self, text, isJSON), check([Shape].self, text, isJSON), check([Tagged].self, text, isJSON), compare(Plain.self, text), compare(Shape.self, text), compare([Shape].self, text),
        ]
        if let wrong = outcomes.compactMap(\.self).first { return .wrong(wrong) }
        return .fine(outputByteCount: text.byteCount * 30)
    }

    private static func check<Value: JSONReadable & JSONWritable & Equatable>(_: Value.Type, _ text: RawSpan, _ isJSON: Bool) -> String? {
        guard let value = try? Value(json: text) else { return nil }
        guard isJSON else { return "\(Value.self) read from what isn't JSON" }
        let written = value.json()
        // Numbers that are too large for `Double` can't be: they're refused. So what's read can be written, and read again.
        do throws(JSONReadingError) {
            let again = try Value(json: written.span.bytes)
            // (A `JSONValue` in it may be an integer now that was a whole `Double`.)
            return again == value || again.json() == written ? nil : "\(Value.self) written and read is another"
        } catch {
            return "\(Value.self) can't be read as it's written: \(error.reason)"
        }
    }

    /// `@JSONRecord` reads what `Codable` does. (Where a member with a default is missing it doesn't, on purpose: these have none.)
    private static func compare<Value: JSONReadable & Codable & Equatable>(_: Value.Type, _ text: RawSpan) -> String? {
        let record = try? Value(json: text), codable = try? JSONTextDecoder().decode(Value.self, from: text)
        if record == codable { return nil }
        return "\(Value.self): @JSONRecord \(record == nil ? "refuses" : "reads"), Codable \(codable == nil ? "refuses" : "reads"); not the same"
    }

    // MARK: Streams

    /// The same values, whatever the pieces that a stream comes in.
    @Sendable private static func streams(_ text: RawSpan) -> FuzzOutcome {
        guard text.byteCount > 2 else { return .fine(outputByteCount: 0) }
        let layout: JSONStream.Layout = text.unsafeLoad(fromByteOffset: 0, as: UInt8.self) & 1 == 0 ? .lines : .elements
        let step = 1 + Int(text.unsafeLoad(fromByteOffset: 1, as: UInt8.self))
        let rest = text.extracting(2...)
        let whole = read(rest, layout, step: rest.byteCount), pieces = read(rest, layout, step: step)
        if whole.values != pieces.values { return .wrong("\(layout): \(whole.values.count) values at once, \(pieces.values.count) in pieces, or others") }
        if whole.isRefused != pieces.isRefused { return .wrong("\(layout): refused at once: \(whole.isRefused), in pieces: \(pieces.isRefused)") }
        if layout == .elements {
            let value = try? JSONValue(json: rest, maximumDepth: 101)
            if case let .array(elements)? = value {
                if whole.isRefused || elements != whole.values { return .wrong("elements aren't the array's") }
            } else if !whole.isRefused { return .wrong("elements of what isn't an array") }
        }
        return .fine(outputByteCount: rest.byteCount * 10)
    }

    private static func read(_ text: RawSpan, _ layout: JSONStream.Layout, step: Int) -> (values: [JSONValue], isRefused: Bool) {
        var stream = JSONStream(layout, maximumDepth: 100), values: [JSONValue] = [], at = 0
        do throws(BytesError) {
            while true {
                while let view = try stream.next() { values.append(view.value) }
                if at == text.byteCount { break }
                let end = min(text.byteCount, at + max(1, step))
                stream.append(text.extracting(at..<end))
                at = end
            }
            stream.finish()
            while let view = try stream.next() { values.append(view.value) }
        } catch {
            return (values, true)
        }
        return (values, false)
    }

    // MARK: Seeds

    @Sendable private static func valueSeeds() -> [[UInt8]] {
        let texts = [
            #"{"a":[1,-2.5e10,true,null,"xé\n\u00e9\ud83d\ude00"],"b":{"c":{},"d":[]}}"#, #"[[[[[[1]]]]],{"a":{"a":{"a":0}}}]"#, "\"\"", "-0.0", "123456789012345678901234567890",
            #" [ 1 , 2.0 , 3e5 , 0.1 , 1.7976931348623157e308 , 5e-324 , 9223372036854775807 , -9223372036854775808 ] "#, #"{"":"","\"":"\\","a b":"\/\b\f\n\r\t"}"#,
        ]
        return texts.map { Array($0.utf8) } + Codecs.files(["simdjson", "json-corpus"], [".json"], most: 4000, count: 60).map(\.bytes)
    }

    @Sendable private static func recordSeeds() -> [[UInt8]] {
        let shapes = [
            #"{"circle":{"radius":1.5}}"#, #"{"line":{"_0":1,"_1":2}}"#, #"{"mixed":{"_0":1,"x":2,"_2":"s"}}"#, #"{"named":{"_0":"x"}}"#, #"{"maybe":{}}"#, #"{"push":{"_0":{"branch":"b","commits":[1,2],"by":null}}}"#,
            #"{"group":{"of":[{"empty":{}},{"circle":{"radius":2}}],"first":{"empty":{}}}}"#, #"{"default":{"in":3}}"#,
        ]
        let tagged = [
            #"{"type":"push","branch":"main","commits":[1]}"#, #"{"x":1,"y":2,"type":"moved"}"#, #"{"type":"bare"}"#, #"{"type":"only","a":1}"#, #"{"type":"ping"}"#, #"{"type":"else","z":[{}]}"#,
            #"{"type":"moved","x":1,"inner":{"type":"moved","x":2,"after":5},"after":1}"#, #"{"type":"push","data":{"branch":"b"}}"#, #"{"data":5,"type":"count"}"#, #"{"type":"limit"}"#, #"{"type":"pair","data":{"_0":1,"_1":"b"}}"#,
            #"{"type":"nested","data":{"type":"ping"}}"#, #"{"data":null,"type":"maybe"}"#,
        ]
        let everything = #"{"integer":-1,"small":200,"huge":170141183460469231731687303715884105727,"real":1.5e3,"short":0.1,"text":"a\u00e9","flag":true,"list":[1,2],"names":{"a":{"x":1,"y":null}},"any":[1,{"b":[]}],"digits":1.00,"renamed":"r"}"#
        return (shapes + ["[" + shapes.joined(separator: ",") + "]"] + tagged + ["[" + tagged.prefix(5).joined(separator: ",") + "]", everything, #"{"x":1.25,"text":"t","list":[1],"inner":{"y":2}}"#]).map { Array($0.utf8) }
    }

    @Sendable private static func streamSeeds() -> [[UInt8]] {
        [
            Array("\u{2}\u{1}{\"a\":1}\n\n[1,2]\r\n\"x\"\n5".utf8), Array("\u{1}\u{2}[1, {\"a\":[\"]\\\"\"]}, \"é\", []]".utf8), Array("\u{1}\u{40} [ ] ".utf8),
            Array("\u{1}\u{7}[".utf8) + (0..<40).flatMap { Array("{\"id\":\($0),\"s\":\"\\u00e9\"},".utf8) } + Array("null]".utf8),
        ]
    }
}

// MARK: Types to read

@JSONRecord struct Push: Codable, Equatable {
    var branch: String
    var commits: [Int]?
    var by: String?
}

@JSONRecord struct Point: Codable, Equatable { var x: Int, y: Int? }

@JSONRecord struct Plain: Codable, Equatable {
    var x: Double
    var text: String
    var list: [UInt16]
    var point: Point?
    var float: Float?
}

@JSONRecord struct Everything: Equatable {
    var integer: Int
    var small: UInt8
    var huge: Int128
    var real: Double
    var short: Float
    var text: String
    var flag: Bool
    var list: [Int] = []
    var names: [String: Point] = [:]
    var any: JSONValue?
    var digits: JSONNumberText?
    @JSONName("renamed") var other: String?
}

/// Without a tag: what the compiler's `Codable` does.
@JSONRecord enum Shape: Codable, Equatable {
    case circle(radius: Double)
    case line(Double, Double)
    case mixed(Int, x: Int, String?)
    case named(String)
    case maybe(value: Int?)
    case push(Push)
    case `default`(in: Int)
    indirect case group(of: [Shape], first: Shape?)
    case empty
}

@JSONRecord struct Bare: Equatable {}

@JSONRecord(tag: "type") enum Tagged: Equatable {
    case push(Push)
    case moved(x: Int, y: Int?)
    case bare(Bare)
    case only(a: Int?, b: Int? = 7)
    case ping
}

@JSONRecord(tag: "type", unknownMembers: .refused) indirect enum StrictTagged: Equatable {
    case push(Push)
    case moved(x: Int, inner: StrictTagged?, after: Int = 0)
    case ping
}

@JSONRecord(tag: "type", content: "data") enum Adjacent: Equatable {
    case push(Push)
    case count(Int)
    case maybe(Int?)
    case limit(Int? = 20)
    case moved(x: Int, y: Int?)
    case pair(Int, String)
    case nested(Tagged)
    case ping
}

@JSONRecord(tag: "type") enum Open: Equatable {
    case ping, moved(x: Int)
    @JSONUnknown case other(String)
}
