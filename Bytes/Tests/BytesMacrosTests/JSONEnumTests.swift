import Bytes
public import BytesJSONMacros
import BytesTestSupport
import Foundation
import Testing

// `@JSONRecord` enums whose cases have values, or a tag, as programs would declare them.

@JSONRecord struct Push: Codable, Equatable {
    var branch: String
    var commits: [Int] = []
    var by: String?
}

@JSONRecord(unknownMembers: .refused) struct StrictPush: Equatable {
    var branch: String
    var inner: Tagged?
    var last: Int?
}

@JSONRecord struct Bare: Codable, Equatable {}

/// Without a tag: what the compiler's `Codable` does.
@JSONRecord enum Shape: Codable, Equatable {
    case circle(radius: Double)
    case rectangle(width: Double, height: Double)
    case line(Double, Double)
    case mixed(Int, x: Int, String?)
    case named(String)
    case maybe(value: Int?)
    case push(Push)
    case `default`(in: Int)
    indirect case group(of: [Shape], first: Shape?)
    case empty
}

@JSONRecord(unknownMembers: .refused) enum StrictShape: Equatable {
    case circle(radius: Double), empty
}

@JSONRecord(tag: "type") enum Tagged: Equatable {
    case push(Push)
    case moved(x: Int, y: Int?)
    case bare(Bare)
    case only(a: Int?, b: Int? = 7)
    case ping
}

@JSONRecord(tag: "type", unknownMembers: .refused) indirect enum StrictTagged: Equatable {
    case push(StrictPush)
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

@JSONRecord(tag: "type", content: "data", unknownMembers: .refused) enum StrictAdjacent: Equatable {
    case moved(x: Int), ping
}

@JSONRecord(tag: "kind", names: .snakeCase) enum Named: Equatable {
    case pullRequest(reviewerCount: Int)
    @JSONName("a \"quoted\"\n") case quoted
    @JSONName("größe") case accented
    case `init`
    case longerThanSixteenBytes(anotherValue: Int)
    case longerThanSixteenBytesToo
}

@JSONRecord(tag: "type") enum Open: Equatable {
    case ping, moved(x: Int)
    @JSONUnknown case other(String)
}

@JSONRecord(tag: "type", content: "data") enum OpenAdjacent: Equatable {
    case ping, count(Int)
    @JSONUnknown case other(String)
}

@JSONRecord(tag: "type", uses: .reading) enum Lossy: Equatable {
    case ping
    @JSONUnknown case other
}

@JSONRecord(tag: "type", content: "data", uses: .reading) enum LossyAdjacent: Equatable {
    case ping
    @JSONUnknown case other
}

@JSONRecord enum Either<Left, Right> {
    case left(Left), right(value: Right)
}

@JSONRecord(tag: "type") enum Envelope<Body, Note> {
    case body(Body), note(text: Note)
}

@JSONRecord(tag: "type") public enum VisibleEvent: Equatable {
    case moved(x: Int), ping
}

private enum Private {
    @JSONRecord enum Inner: Equatable {
        case a(x: Int), b
    }
}

/// A record with a member that's called as its enum's tag is.
@JSONRecord struct Typed: Equatable { var type: String, x: Int? }
@JSONRecord(tag: "type") enum Doubled: Equatable { case a(Typed) }

/// Values inside each other, for texts whose tags come last.
@JSONRecord(tag: "t") indirect enum Nest: Equatable { case wrap(inner: Nest), leaf }
@JSONRecord(tag: "t", content: "c") indirect enum AdjacentNest: Equatable { case wrap(AdjacentNest), leaf }
@JSONRecord indirect enum PlainNest: Equatable { case wrap(PlainNest), leaf }
@JSONRecord(unknownMembers: .refused) struct NestLink: Equatable { var inner: RecordNest? }
@JSONRecord(tag: "t") indirect enum RecordNest: Equatable { case wrap(NestLink) }

private func read<Value: JSONReadable>(_: Value.Type = Value.self, _ text: String, maximumDepth: Int = 128) throws(JSONReadingError) -> Value {
    try Value(json: Array(text.utf8), maximumDepth: maximumDepth)
}

private func error<Value: JSONReadable>(_: Value.Type, _ text: String, maximumDepth: Int = 128) -> String? {
    do throws(JSONReadingError) {
        _ = try read(Value.self, text, maximumDepth: maximumDepth)
        return nil
    } catch { return "\(error.reason) \(error.offset) \(error.path)" }
}

private func failure(_ reason: JSONReadingError.Reason, _ offset: Int, _ path: [JSONPathComponent] = []) -> String { "\(reason) \(offset) \(path)" }

private func text(_ value: some JSONWritable) -> String { String(decoding: value.json(), as: UTF8.self) }

@Suite struct JSONEnumTests {
    // MARK: As Codable

    static let shapes: [Shape] = [
        .circle(radius: 1.5), .rectangle(width: 1, height: -2.25), .line(0, 1e30), .mixed(1, x: 2, "three"), .mixed(1, x: 2, nil), .named("a \"b\" \u{1} é"), .maybe(value: 5), .maybe(value: nil),
        .push(Push(branch: "main", commits: [1, 2], by: "me")), .push(Push(branch: "")), .default(in: 3), .empty, .group(of: [], first: nil),
        .group(of: [.empty, .group(of: [.circle(radius: 2)], first: .maybe(value: nil))], first: .line(1, 2)),
    ]

    @Test(arguments: shapes) func `written and read as the compiler's Codable does`(shape: Shape) throws {
        let ours = shape.json(), encoder = JSONEncoder()
        #expect(try JSONDecoder().decode(Shape.self, from: Data(ours)) == shape)
        #expect(try Shape(json: ours) == shape)
        encoder.outputFormatting = .sortedKeys
        let theirs = try encoder.encode(shape)
        #expect(try Shape(json: Array(theirs)) == shape)
        // The same members, those that are `nil` left out by both.
        func sorted(_ data: Data) throws -> Data { try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys) }
        #expect(try sorted(Data(ours)) == sorted(theirs))
    }

    @Test(arguments: [
        #"{"empty":{}}"#, #"{"empty":{"a":1}}"#, #"{"empty":{},"zzz":1}"#, #"{"zzz":[1,{}],"empty":{}}"#, #"{"empty":null}"#, #"{"empty":5}"#, #"{"empty":[]}"#, #"{"empty":""}"#, #""empty""#, "null", "[]", "{}", "5",
        #"{"zzz":1}"#, #"{"empty":{},"circle":{"radius":1}}"#, #"{"circle":{"radius":1},"empty":{}}"#, #"{"circle":{"radius":1},"empty":5}"#, #"{"circle":{"radius":1},"circle":{"radius":2}}"#,
        #"{"circle":{"radius":1},"circle":5}"#, #"{"circle":{}}"#, #"{"circle":{"radius":null}}"#, #"{"circle":{"radius":"1"}}"#, #"{"circle":{"radius":1,"x":2}}"#, #"{"circle":null}"#, #"{"circle":[1]}"#, #"{"circle":1}"#,
        #"{"c\u0069rcle":{"r\u0061dius":1}}"#, #"{"line":{"_0":1,"_1":2}}"#, #"{"line":{"_1":1,"_0":2}}"#, #"{"line":{"_0":1}}"#, #"{"line":[1,2]}"#, #"{"mixed":{"_0":1,"x":2,"_2":null}}"#,
        #"{"mixed":{"_0":1,"x":2}}"#, #"{"mixed":{"_0":1,"_1":2}}"#, #"{"maybe":{}}"#, #"{"maybe":{"value":null}}"#, #"{"maybe":null}"#, #"{"named":{"_0":"x"}}"#, #"{"named":"x"}"#, #"{"push":{"_0":{"branch":"b","commits":[]}}}"#,
        #"{"push":{"branch":"b","commits":[]}}"#, #"{"default":{"in":1}}"#, #"{"group":{"of":[{"empty":{}},{"line":{"_0":1,"_1":2}}],"first":{"empty":{}}}}"#, #"{"group":{"of":[{"empty":{}},{}]}}"#, #"{"Empty":{}}"#, #"{"":{}}"#,
    ]) func `what's read and refused is what the compiler's Codable does`(text: String) {
        let theirs = try? JSONDecoder().decode(Shape.self, from: Data(text.utf8)), ours = try? read(Shape.self, text)
        #expect(ours == theirs, "\(text)")
        // With enough after it for the names to be compared whole.
        let padded = text + String(repeating: " ", count: 40)
        #expect((try? read([Shape].self, "[\(padded)]"))?.first == theirs, "\(text)")
    }

    @Test func `the one difference to Codable, a default`() throws {
        // (`Codable` refuses it.)
        #expect(try read(Shape.self, #"{"push":{"_0":{"branch":"b"}}}"#) == .push(Push(branch: "b")))
        #expect(try read(Tagged.self, #"{"type":"only"}"#) == .only(a: nil, b: 7))
        #expect(text(Tagged.only(a: nil, b: nil)) == #"{"type":"only","b":null}"#)
        #expect(try read(Tagged.self, text(Tagged.only(a: nil, b: nil))) == .only(a: nil, b: nil))
    }

    @Test func `what's wrong without a tag, and where`() {
        #expect(error(Shape.self, "{}") == failure(.refused("no case of Shape"), 0))
        #expect(error([Shape].self, #"[{"empty":{}}, {"zzz":1}]"#) == failure(.refused("no case of Shape"), 15, [.index(1)]))
        #expect(error(Shape.self, #"{"empty":{},"circle":{"radius":1}}"#) == failure(.refused("two cases of Shape"), 21))
        #expect(error(Shape.self, #"{"circle":{"radius":"x"}}"#) == failure(.mismatch(expected: "number"), 20, [.name("circle"), .name("radius")]))
        #expect(error(Shape.self, #"{"circle":{}}"#) == failure(.missing(name: "radius"), 10, [.name("circle")]))
        #expect(error(Shape.self, #"{"empty":null}"#) == failure(.mismatch(expected: "object"), 9, [.name("empty")]))
        #expect(error(StrictShape.self, #"{"x":1,"empty":{}}"#) == failure(.unknown(name: "x"), 2))
        #expect(error(StrictShape.self, #"{"empty":{},"x":1}"#) == failure(.unknown(name: "x"), 13))
        #expect(error(StrictShape.self, #"{"empty":{"x":1}}"#) == failure(.unknown(name: "x"), 11, [.name("empty")]))
        #expect(error(StrictShape.self, #"{"circle":{"radius":1,"x":1}}"#) == failure(.unknown(name: "x"), 23, [.name("circle")]))
        #expect(error(StrictShape.self, #"{"circle":{"radius":1}}"#) == nil && error(StrictShape.self, #"{"empty":{}}"#) == nil)
    }

    // MARK: Tags

    @Test func `the tag among the members, written first`() throws {
        for (value, expected) in [
            (.push(Push(branch: "main", commits: [1])), #"{"type":"push","branch":"main","commits":[1]}"#), (.moved(x: 1, y: nil), #"{"type":"moved","x":1}"#), (.moved(x: 1, y: 2), #"{"type":"moved","x":1,"y":2}"#),
            (.bare(Bare()), #"{"type":"bare"}"#), (.only(a: 1, b: 2), #"{"type":"only","a":1,"b":2}"#), (.ping, #"{"type":"ping"}"#),
        ] as [(Tagged, String)] {
            #expect(text(value) == expected)
            #expect(try read(Tagged.self, expected) == value)
            #expect(text([value, value]) == "[\(expected),\(expected)]")
            #expect(try read([Tagged].self, "[\(expected),\(expected)]") == [value, value])
        }
    }

    @Test func `the tag beside a content`() throws {
        for (value, expected) in [
            (.push(Push(branch: "main")), #"{"type":"push","data":{"branch":"main","commits":[]}}"#), (.count(3), #"{"type":"count","data":3}"#), (.maybe(nil), #"{"type":"maybe"}"#), (.maybe(1), #"{"type":"maybe","data":1}"#),
            (.limit(nil), #"{"type":"limit","data":null}"#), (.limit(1), #"{"type":"limit","data":1}"#), (.moved(x: 1, y: nil), #"{"type":"moved","data":{"x":1}}"#), (.pair(1, "a"), #"{"type":"pair","data":{"_0":1,"_1":"a"}}"#),
            (.nested(.ping), #"{"type":"nested","data":{"type":"ping"}}"#), (.ping, #"{"type":"ping"}"#),
        ] as [(Adjacent, String)] {
            #expect(text(value) == expected)
            #expect(try read(Adjacent.self, expected) == value)
            // The other way round.
            var object = try #require(try JSONValue(json: Array(expected.utf8).span.bytes).object)
            object.members.reverse()
            let turned = JSONValue.object(object)
            #expect(try [Adjacent](json: JSONValue.array([turned, turned]).json()) == [value, value])
        }
        #expect(try read(Adjacent.self, #"{"type":"limit"}"#) == .limit(20))
        #expect(try read(Adjacent.self, #"{"type":"ping","data":[1,{"x":2}]}"#) == .ping)
        #expect(try read(Adjacent.self, #"{"data":[1,{"x":2}],"type":"ping"}"#) == .ping)
        #expect(try read(Adjacent.self, #"{"data":1,"type":"count","data":2,"type":"ping"}"#) == .count(1))
    }

    /// Each place that the tag can have, its name and value with escapes or without, others and repeats around it.
    @Test func `the tag anywhere`() throws {
        let members = [#""branch":"main""#, #""commits":[1,2]"#, #""by":"me""#, #""other":{"type":"moved","x":[{}]}"#]
        let expected = Tagged.push(Push(branch: "main", commits: [1, 2], by: "me"))
        for tag in [#""type":"push""#, #""type" : "push""#, #""t\u0079pe":"push""#, #""type":"\u0070ush""#, #""type":"push","type":"moved""#, #""type":"push","type":5"#] {
            for place in 0...members.count {
                for blanks in ["", " \n"] {
                    let text = "{" + blanks + (members[..<place] + [tag] + members[place...]).joined(separator: "," + blanks) + blanks + "}"
                    #expect(try read(Tagged.self, text) == expected, "\(text)")
                    #expect(try read([Tagged].self, "[\(text),\(text)]") == [expected, expected], "\(text)")
                }
            }
            #expect(try read(Tagged.self, "{\"x\":1,\(tag.replacing("push", with: "ping").replacing(#"\u0070ush"#, with: "ping"))}") == .ping)
        }
        #expect(try read(Tagged.self, #"{"y":2,"type":"moved","x":1}"#) == .moved(x: 1, y: 2))
        #expect(try read(Tagged.self, #"{"x":1,"type":"moved","x":3}"#) == .moved(x: 1, y: nil))
    }

    @Test func `what's wrong with a tag, and where`() {
        #expect(error(Tagged.self, "{}") == failure(.missing(name: "type"), 0))
        #expect(error([Tagged].self, #"[{"type":"ping"}, {"x":1}]"#) == failure(.missing(name: "type"), 18, [.index(1)]))
        #expect(error(Tagged.self, #"{"type":5}"#) == failure(.mismatch(expected: "string"), 8, [.name("type")]))
        #expect(error(Tagged.self, #"{"x":1,"type":null}"#) == failure(.mismatch(expected: "string"), 14, [.name("type")]))
        #expect(error(Tagged.self, #"{"type":"pong"}"#) == failure(.refused(#"no Tagged is "pong""#), 8, [.name("type")]))
        #expect(error(Tagged.self, #"{"type":"pong","and":"more than the bytes that are compared at once"}"#) == failure(.refused(#"no Tagged is "pong""#), 8, [.name("type")]))
        for other in ["null", "[]", "5", #""ping""#] { #expect(error([Tagged].self, "[\(other)]") == failure(.mismatch(expected: "object"), 1, [.index(0)])) }
        #expect(error(Tagged.self, #"{"type":"moved"}"#) == failure(.missing(name: "x"), 0))
        #expect(error(Tagged.self, #"{"y":1,"type":"moved"}"#) == failure(.missing(name: "x"), 0))
        #expect(error(Tagged.self, #"{"type":"push","branch":1}"#) == failure(.mismatch(expected: "string"), 24, [.name("branch")]))
        #expect(error(Tagged.self, #"{"type":"ping","x":tru}"#) == failure(.text(.invalidValue), 22, [.name("x")]))
        #expect(error(Adjacent.self, #"{"data":1}"#) == failure(.missing(name: "type"), 0))
        #expect(error(Adjacent.self, #"{"type":"count"}"#) == failure(.missing(name: "data"), 0))
        #expect(error(Adjacent.self, #"{"type":"moved"}"#) == failure(.missing(name: "data"), 0))
        #expect(error(Adjacent.self, #"{"type":"moved","data":{"x":"1"}}"#) == failure(.mismatch(expected: "number"), 28, [.name("data"), .name("x")]))
        #expect(error(Adjacent.self, #"{"data":{"x":"1"},"type":"moved"}"#) == failure(.mismatch(expected: "number"), 13, [.name("data"), .name("x")]))
        #expect(error(Adjacent.self, #"{"type":5}"#) == failure(.mismatch(expected: "string"), 8, [.name("type")]))
        #expect(error(Adjacent.self, #"{"data":1,"type":"pong"}"#) == failure(.refused(#"no Adjacent is "pong""#), 17, [.name("type")]))
    }

    /// A record that refuses members it doesn't know lets its enum's tag through, and no other.
    @Test func `tags beside members that would be refused`() throws {
        let push = StrictTagged.push(StrictPush(branch: "b", inner: nil, last: 1))
        for text in [#"{"type":"push","branch":"b","last":1}"#, #"{"branch":"b","type":"push","last":1}"#, #"{"branch":"b","last":1,"type":"push"}"#, #"{"branch":"b","last":1,"t\u0079pe":"push"}"#,
                     #"{"type":"push","branch":"b","last":1,"type":"ping"}"#, #"{"branch":"b","type":"push","last":1,"type":"ping","typ\u0065":0}"#] {
            #expect(try read(StrictTagged.self, text) == push, "\(text)")
        }
        // (Another tagged value inside, before the outer tag and after.)
        for inner in [#"{"type":"ping"}"#, #"{"branch":"i","type":"push"}"#, #"{"type":"push","branch":"i"}"#] {
            let value: Tagged = inner.contains("push") ? .push(Push(branch: "i")) : .ping
            for text in [#"{"type":"push","branch":"b","inner":\#(inner),"last":1}"#, #"{"branch":"b","inner":\#(inner),"last":1,"type":"push"}"#, #"{"inner":\#(inner),"type":"push","branch":"b","last":1}"#] {
                #expect(try read(StrictTagged.self, text) == .push(StrictPush(branch: "b", inner: value, last: 1)), "\(text)")
            }
        }
        #expect(try read(StrictTagged.self, #"{"inner":{"after":1,"x":2,"type":"moved"},"x":1,"after":3,"type":"moved"}"#) == .moved(x: 1, inner: .moved(x: 2, inner: nil, after: 1), after: 3))
        #expect(error(StrictTagged.self, #"{"type":"push","branch":"b","typo":1}"#) == failure(.unknown(name: "typo"), 29))
        #expect(error(StrictTagged.self, #"{"branch":"b","typo":1,"type":"push"}"#) == failure(.unknown(name: "typo"), 15))
        #expect(error(StrictTagged.self, #"{"type":"moved","x":1,"z":1}"#) == failure(.unknown(name: "z"), 23))
        #expect(error(StrictTagged.self, #"{"z":1,"type":"moved","x":1}"#) == failure(.unknown(name: "z"), 2))
        #expect(error(StrictTagged.self, #"{"type":"ping","z":1}"#) == failure(.unknown(name: "z"), 16))
        #expect(error(StrictTagged.self, #"{"type":"ping","type":1}"#) == nil && error(StrictTagged.self, #"{"type":"ping"}"#) == nil)
        // The struct by itself, after it was a case's value and inside of one, has no tag.
        #expect(error(StrictPush.self, #"{"type":"push","branch":"b"}"#) == failure(.unknown(name: "type"), 2))
        #expect(error([StrictAdjacent].self, #"[{"type":"moved","data":{"x":1}},{"type":"moved","data":{"type":"moved","x":1}}]"#) == failure(.unknown(name: "type"), 58, [.index(1), .name("data")]))
        #expect(error(StrictAdjacent.self, #"{"type":"ping","x":1}"#) == failure(.unknown(name: "x"), 16))
        #expect(error(StrictAdjacent.self, #"{"type":"ping","data":null}"#) == nil)
    }

    @Test func `names of cases and values`() throws {
        for (value, expected) in [
            (.pullRequest(reviewerCount: 2), #"{"kind":"pull_request","reviewer_count":2}"#), (.quoted, #"{"kind":"a \"quoted\"\n"}"#), (.accented, #"{"kind":"größe"}"#), (.`init`, #"{"kind":"init"}"#),
            (.longerThanSixteenBytes(anotherValue: 1), #"{"kind":"longer_than_sixteen_bytes","another_value":1}"#), (.longerThanSixteenBytesToo, #"{"kind":"longer_than_sixteen_bytes_too"}"#),
        ] as [(Named, String)] {
            #expect(text(value) == expected)
            #expect(try read(Named.self, expected) == value)
            #expect(try read([Named].self, "[\(expected),\(expected)]") == [value, value])
        }
    }

    @Test func `tags that nobody knows`() throws {
        for (text, name) in [(#"{"type":"pong"}"#, "pong"), (#"{"at":{"x":1},"type":"pong","x":[2]}"#, "pong"), (#"{"type":"","x":[2]}"#, ""), (#"{"type":"p\u006fng \n","x":"more than the bytes compared"}"#, "pong \n")] {
            #expect(try read([Open].self, "[\(text),\(text)]") == [.other(name), .other(name)])
            #expect(try read(OpenAdjacent.self, text) == .other(name))
            #expect(try read(Lossy.self, text) == .other && read(LossyAdjacent.self, text) == .other)
            #expect(try read(Open.self, BytesMacrosTests.text(Open.other(name))) == .other(name))
        }
        #expect(text(Open.other("a\"b")) == #"{"type":"a\"b"}"# && text(OpenAdjacent.other("x")) == #"{"type":"x"}"#)
        #expect(try read(Open.self, #"{"x":1,"type":"moved"}"#) == .moved(x: 1) && read(Lossy.self, #"{"type":"ping"}"#) == .ping && read(OpenAdjacent.self, #"{"data":1,"type":"count"}"#) == .count(1))
        for text in [#"{"type":5}"#, #"{"type":null}"#, "{}", #"{"type":"pong","x":tru}"#, #"{"type":"pong""#, #"{"type":"pong",}"#] {
            #expect(error(Open.self, text) != nil && error(OpenAdjacent.self, text) != nil && error(Lossy.self, text) != nil && error(LossyAdjacent.self, text) != nil, "\(text)")
        }
    }

    /// (As documented: such a member can't be told from the tag.)
    @Test func `a member with the tag's name`() throws {
        #expect(try read(Doubled.self, #"{"x":1,"type":"a"}"#) == .a(Typed(type: "a", x: 1)))
        #expect(text(Doubled.a(Typed(type: "b", x: 1))) == #"{"type":"a","type":"b","x":1}"#)
        #expect(try read(Doubled.self, #"{"type":"a","type":"b"}"#) == .a(Typed(type: "a", x: nil)))
    }

    @Test func `generic, public, and private enums`() throws {
        let either = try read([Either<Int, [String]>].self, #"[{"left":{"_0":1}},{"right":{"value":["a"]}}]"#)
        #expect(text(either) == #"[{"left":{"_0":1}},{"right":{"value":["a"]}}]"#)
        let envelope = try read(Envelope<Push, String?>.self, #"{"branch":"b","commits":[],"type":"body"}"#)
        #expect(text(envelope) == #"{"type":"body","branch":"b","commits":[]}"#)
        #expect(text(Envelope<Push, String?>.note(text: nil)) == #"{"type":"note"}"#)
        #expect(try read(VisibleEvent.self, #"{"type":"moved","x":1}"#) == .moved(x: 1))
        #expect(try read(Private.Inner.self, #"{"a":{"x":1}}"#) == .a(x: 1))
    }

    // MARK: Every text

    /// Every cut of a text, right before a page that can't be read, is refused; and the text itself isn't.
    @Test func `texts cut short`() {
        let region = GuardedRegion()
        func check<Value: JSONReadable & Equatable>(_: Value.Type, _ texts: [String]) {
            for text in texts {
                let bytes = Array(text.utf8)
                for count in 0...bytes.count {
                    let buffer = unsafe region.buffer(count, atEnd: true)
                    unsafe buffer.copyBytes(from: bytes[..<count])
                    let value = unsafe try? Value(json: RawSpan(_unsafeBytes: UnsafeRawBufferPointer(buffer)))
                    #expect((value != nil) == (count == bytes.count), "\(text.prefix(count))")
                }
            }
        }
        check(Shape.self, Self.shapes.map(text) + [#"{"other":[1],"circle":{"radius":1.5}, "x" : null}"#])
        check(Tagged.self, [#"{"type":"push","branch":"main","commits":[1,2],"other":"a string that's long enough"}"#, #"{"other":[{}],"branch":"main","commits":[1,2],"type":"push"}"#, #"{"type":"ping"}"#, #"{"x":1,"type":"moved"}"#])
        check(StrictTagged.self, [#"{"type":"push","branch":"main","inner":{"type":"ping"}}"#, #"{"inner":{"type":"ping"},"branch":"main","t\u0079pe":"push"}"#])
        check(Adjacent.self, [#"{"type":"push","data":{"branch":"main"}}"#, #"{"data":{"branch":"main"},"type":"push"}"#, #"{"data":{"type":"ping"},"x":1,"type":"nested"}"#, #"{"type":"maybe"}"#])
        check(Open.self, [#"{"type":"pong","x":1}"#, #"{"x":1,"type":"pong"}"#])
    }

    /// Values inside each other, each with its tag last, up to the last that's allowed.
    @Test func `the greatest depth`() {
        // The stack that Swift Concurrency's threads have is enough for the default, but not for a debug build's frames.
        #if DEBUG
        let size = 8 << 20
        #else
        let size = 512 << 10
        #endif
        let isDone = DispatchSemaphore(value: 0)
        let thread = Thread {
            Self.checkDepth()
            isDone.signal()
        }
        thread.stackSize = size
        thread.start()
        isDone.wait()
    }

    private static func checkDepth() {
        func nested(_ count: Int, _ opening: String, _ closing: String, _ leaf: String) -> String { String(repeating: opening, count: count) + leaf + String(repeating: closing, count: count) }
        func check<Value: JSONReadable>(_: Value.Type, _ text: (Int) -> String, perLevel: Int, last: Int) {
            for depth in [2, 40, 128] {
                let count = (depth - last) / perLevel
                #expect(error(Value.self, text(count), maximumDepth: count * perLevel + last) == nil, "\(Value.self) \(depth)")
                #expect(error(Value.self, text(count), maximumDepth: count * perLevel + last - 1)?.hasPrefix("text(") == true, "\(Value.self) \(depth)")
            }
        }
        check(Nest.self, { nested($0, #"{"inner":"#, #","t":"wrap"}"#, #"{"t":"leaf"}"#) }, perLevel: 1, last: 1)
        check(Nest.self, { nested($0, #"{"t":"wrap","inner":"#, "}", #"{"t":"leaf"}"#) }, perLevel: 1, last: 1)
        check(AdjacentNest.self, { nested($0, #"{"c":"#, #","t":"wrap"}"#, #"{"t":"leaf"}"#) }, perLevel: 1, last: 1)
        check(PlainNest.self, { nested($0, #"{"wrap":{"_0":"#, "}}", #"{"leaf":{}}"#) }, perLevel: 2, last: 2)
        check(RecordNest.self, { nested($0, #"{"inner":"#, #","t":"wrap"}"#, #"{"t":"wrap"}"#) }, perLevel: 1, last: 1)
    }

    // MARK: At random

    /// Values made at random, written, and read again: as they are, and with each object's members in another order and others between them.
    @Test(arguments: 0..<4) func `written and read at random`(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        for _ in 0..<150 {
            let shape = Self.shape(&random, depth: 3), tagged = Self.tagged(&random), strict = Self.strict(&random, depth: 3), adjacent = Self.adjacent(&random)
            #expect(try Shape(json: shape.json()) == shape && Tagged(json: tagged.json()) == tagged && StrictTagged(json: strict.json()) == strict && Adjacent(json: adjacent.json()) == adjacent)
            func turned(_ value: some JSONWritable, addsOthers: Bool = true) throws -> [UInt8] {
                try Self.shuffled(JSONValue(json: value.json().span.bytes), addsOthers: addsOthers, &random).json()
            }
            let texts = try (turned(shape), turned(tagged), turned(strict, addsOthers: false), turned(adjacent))
            #expect(try Shape(json: texts.0) == shape, "\(String(decoding: texts.0, as: UTF8.self))")
            #expect(try JSONDecoder().decode(Shape.self, from: Data(texts.0)) == shape, "\(String(decoding: texts.0, as: UTF8.self))")
            #expect(try Tagged(json: texts.1) == tagged, "\(String(decoding: texts.1, as: UTF8.self))")
            #expect(try StrictTagged(json: texts.2) == strict, "\(String(decoding: texts.2, as: UTF8.self))")
            #expect(try Adjacent(json: texts.3) == adjacent, "\(String(decoding: texts.3, as: UTF8.self))")
        }
    }

    private static func shuffled(_ value: JSONValue, addsOthers: Bool, _ random: inout SplitMix64) -> JSONValue {
        switch value {
        case let .array(elements): return .array(elements.map { shuffled($0, addsOthers: addsOthers, &random) })
        case let .object(object):
            var members = object.members.map { JSONObject.Member(name: $0.name, value: shuffled($0.value, addsOthers: addsOthers, &random)) }
            if addsOthers {
                for index in 0..<Int.random(in: 0...2, using: &random) { members.append(JSONObject.Member(name: "other\(index)", value: [["type": "ping", "data": 5], "circle", .null])) }
            }
            var result = JSONObject()
            result.members = members.shuffled(using: &random)
            return .object(result)
        default: return value
        }
    }

    private static func string(_ random: inout SplitMix64) -> String {
        String((0..<Int.random(in: 0...24, using: &random)).map { _ in (["a", "Z", "\"", "\\", "\n", "é", "😀", "}"] as [Character]).randomElement(using: &random)! })
    }

    private static func push(_ random: inout SplitMix64) -> Push {
        Push(branch: string(&random), commits: (0..<Int.random(in: 0...3, using: &random)).map { _ in Int.random(in: .min ... .max, using: &random) }, by: Bool.random(using: &random) ? string(&random) : nil)
    }

    private static func shape(_ random: inout SplitMix64, depth: Int) -> Shape {
        func double() -> Double { Double(Int.random(in: -1_000_000...1_000_000, using: &random)) / 64 }
        return switch Int.random(in: 0..<(depth > 0 ? 11 : 9), using: &random) {
        case 0: .circle(radius: double())
        case 1: .rectangle(width: double(), height: double())
        case 2: .line(double(), double())
        case 3: .mixed(1, x: 2, Bool.random(using: &random) ? string(&random) : nil)
        case 4: .named(string(&random))
        case 5: .maybe(value: Bool.random(using: &random) ? 1 : nil)
        case 6: .push(push(&random))
        case 7: .default(in: -5)
        case 8: .empty
        default: .group(of: (0..<Int.random(in: 0...3, using: &random)).map { _ in shape(&random, depth: depth - 1) }, first: Bool.random(using: &random) ? shape(&random, depth: depth - 1) : nil)
        }
    }

    private static func tagged(_ random: inout SplitMix64) -> Tagged {
        switch Int.random(in: 0..<5, using: &random) {
        case 0: .push(push(&random))
        case 1: .moved(x: 1, y: Bool.random(using: &random) ? 2 : nil)
        case 2: .bare(Bare())
        case 3: .only(a: Bool.random(using: &random) ? 1 : nil, b: Bool.random(using: &random) ? 2 : nil)
        default: .ping
        }
    }

    private static func strict(_ random: inout SplitMix64, depth: Int) -> StrictTagged {
        switch Int.random(in: 0..<3, using: &random) {
        case 0: .push(StrictPush(branch: string(&random), inner: Bool.random(using: &random) ? tagged(&random) : nil, last: Bool.random(using: &random) ? 1 : nil))
        case 1: .moved(x: 1, inner: depth > 0 ? strict(&random, depth: depth - 1) : nil, after: 2)
        default: .ping
        }
    }

    private static func adjacent(_ random: inout SplitMix64) -> Adjacent {
        switch Int.random(in: 0..<8, using: &random) {
        case 0: .push(push(&random))
        case 1: .count(Int.random(in: 0...1000, using: &random))
        case 2: .maybe(Bool.random(using: &random) ? 1 : nil)
        case 3: .limit(Bool.random(using: &random) ? 1 : nil)
        case 4: .moved(x: 1, y: Bool.random(using: &random) ? 2 : nil)
        case 5: .pair(1, string(&random))
        case 6: .nested(tagged(&random))
        default: .ping
        }
    }
}
