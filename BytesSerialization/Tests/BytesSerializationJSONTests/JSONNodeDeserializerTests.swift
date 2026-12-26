import BytesJSON
import BytesSerializationJSON
import BytesTestSupport
import Serialization
import SerializationJSON
import Testing

@JSONDeserializable
struct Everything: Equatable {
    var a: Int
    var b: String?
    var c: [Inner]
    var d: [String: Inner]
    @SerializedName("e_name") var e: Bool
    @DeserializationDefault(5) var f: Int8
    var g: [Int: String]
    var h: Double
    var i: UInt64?
    var j: Float
    var k: Shape
}

@JSONDeserializable
struct Inner: Equatable {
    var name: String
    var values: [[Double]]
}

@JSONDeserializable
enum Shape: Equatable {
    case circle(radius: Double)
    case square(width: Int, height: Int)
    case point
}

/// The names that a `Decodable` type sees.
struct Names: Decodable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue _: Int) { nil }
    }

    let names: [String]
    init(from decoder: any Decoder) throws { names = try decoder.container(keyedBy: Key.self).allKeys.map(\.stringValue) }
}

struct Plain: Decodable, Equatable {
    var x: Int
    var y: [String]
}

@Suite struct JSONNodeDeserializerTests {
    private enum Outcome<Value: Equatable>: Equatable {
        case value(Value), failure
    }

    /// The same value as from the library's own parser, or an error from both.
    private static func problem<T: JSONDeserializable & Equatable>(_ type: T.Type, _ text: [UInt8]) -> String? {
        var reader = JSONReader()
        var ours = Outcome<T>.failure, theirs = Outcome<T>.failure, errors: [String] = []
        do throws(DeserializationError) { ours = try .value(reader.deserialize(type, from: text.span.bytes)) } catch { errors.append("ours: \(error)") }
        do throws(DeserializationError) { theirs = try .value(JSONDeserializer().deserialize(type, from: text.span.bytes)) } catch { errors.append("theirs: \(error)") }
        return ours == theirs ? nil : "\(String(decoding: text, as: UTF8.self)): \(ours), not \(theirs); \(errors)"
    }

    private static func problem<T: JSONDeserializable & Equatable>(_ type: T.Type, _ text: String) -> String? { problem(type, Array(text.utf8)) }

    private static let everything = #"""
    {"b":"x\ny","a":7,"unknown":[{"a":[1,{"b":2}]}],"d":{"k\u0065y":{"name":"é","values":[[1,2.5],[]]}},"c":[{"values":[],"name":""},{"name":"日本語","values":[[0]]}],
     "e_name":true,"g":{"1":"one","-2":"two"},"h":1.25e2,"i":18446744073709551615,"j":0.1,"k":{"square":{"width":1,"height":2}}}
    """#

    @Test func `a type with everything in it`() throws {
        var reader = JSONReader()
        let text = Array(Self.everything.utf8), value = try reader.deserialize(Everything.self, from: text.span.bytes)
        #expect(value.a == 7 && value.b == "x\ny" && value.f == 5 && value.g == [1: "one", -2: "two"] && value.i == .max && value.k == .square(width: 1, height: 2))
        #expect(value.d["key"] == Inner(name: "é", values: [[1, 2.5], []]))
        #expect(Self.problem(Everything.self, text) == nil)
    }

    @Test func `changed values`() {
        for (old, new) in [
            (#""a":7"#, #""a":"7""#), (#""a":7,"#, ""), (#""a":7"#, #""a":null"#), (#""a":7"#, #""a":7,"a":8"#), (#""b":"x\ny""#, #""b":3"#), (#""b":"x\ny""#, #""b":null"#), ("[1,2.5]", "[1,null]"),
            ("[0]", "0"), (#""name":"é","#, ""), (#""name":"é""#, #""n\u0061me":"é""#), (#""h":1.25e2"#, #""h":1"#), (#""h":1.25e2"#, #""h":1e999"#), ("18446744073709551615", "18446744073709551616"),
            ("18446744073709551615", "-1"), (#""-2":"two""#, #""two":"two""#), (#""j":0.1"#, #""j":3e38"#), (#""k":{"square":{"width":1,"height":2}}"#, #""k":{"point":{}}"#),
            (#""k":{"square":{"width":1,"height":2}}"#, #""k":{"circle":{"radius":3}}"#), (#""k":{"square":{"width":1,"height":2}}"#, #""k":{"line":{}}"#),
            (#""k":{"square":{"width":1,"height":2}}"#, #""k":{}"#), (#""k":{"square":{"width":1,"height":2}}"#, #""k":{"square":{"height":2}}"#), (#""k":{"square":{"width":1,"height":2}}"#, #""k":3"#),
            (#""e_name":true"#, #""e_name":true,"f":300"#), (#""e_name":true"#, #""e_name":true,"f":-3"#), (#""a":7"#, #""a":70e-1"#),
        ] {
            let text = Self.everything.replacing(old, with: new, maxReplacements: 1)
            #expect(text != Self.everything)
            #expect(Self.problem(Everything.self, text) == nil)
        }
    }

    /// Any byte made another: what one accepts, the other does, except where the library's parser doesn't look (a value that's passed over).
    @Test func `random changes`() {
        var random = SplitMix64(seed: 3)
        let text = Array(Self.everything.utf8), bytes = Array(#"[]{}",:0123456789.-+eEtfn\/ "#.utf8)
        for _ in 0..<20000 {
            var changed = text
            changed[Int(random.next() % UInt64(text.count))] = bytes[Int(random.next() % UInt64(bytes.count))]
            var reader = JSONReader()
            guard let ours = try? reader.deserialize(Everything.self, from: changed.span.bytes) else { continue }
            guard let theirs = try? JSONDeserializer().deserialize(Everything.self, from: changed.span.bytes) else {
                // (Its parser refuses a zero with an exponent.)
                let string = String(decoding: changed, as: UTF8.self)
                if string.contains(/"j":0[eE]/) { continue }
                Issue.record("Only read by ours: \(string)")
                return
            }
            #expect(ours == theirs, "\(String(decoding: changed, as: UTF8.self))")
        }
    }

    @Test(arguments: [
        "0", "-0", "1", "-1", "127", "128", "255", "256", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "18446744073709551616", "1.5", "true", "null", "\"a\"", "[]", "{}",
        "340282366920938463463374607431768211455", "0.1", "16777217", "123456789",
    ]) func scalars(_ text: String) {
        func check<T: JSONDeserializable & Equatable>(_: T.Type) {
            for text in ["[\(text)]", "[ \(text) , \(text) ]"] { #expect(Self.problem([T].self, text) == nil) }
            #expect(Self.problem([String: T].self, #"{"a":\#(text)}"#) == nil)
            #expect(Self.problem([T?].self, "[\(text),null]") == nil)
        }
        check(Int.self)
        check(Int8.self)
        check(Int16.self)
        check(Int32.self)
        check(Int64.self)
        check(Int128.self)
        check(UInt.self)
        check(UInt8.self)
        check(UInt16.self)
        check(UInt32.self)
        check(UInt64.self)
        check(UInt128.self)
        check(Double.self)
        check(Float.self)
        check(Bool.self)
        check(String.self)
    }

    /// The library's own kind of value, which goes by way of `deserializeAny`, and types that are only `Decodable`.
    @Test func `values of any kind, and Decodable types`() throws {
        var reader = JSONReader()
        let text = Array(#"{"a":[1,2.5,null,true,"x\u00e9"],"b":{}}"#.utf8)
        let ours = try reader.deserialize(JSONPrimitive.self, from: text.span.bytes), theirs = try JSONDeserializer().deserialize(JSONPrimitive.self, from: text.span.bytes)
        #expect("\(ours)" == "\(theirs)")
        let plain = Array(#"{"y":["a","b"],"x":3}"#.utf8), view = try reader.read(plain.span.bytes)
        #expect(try JSONNodeDeserializer(view).deserialize(Plain.self) == Plain(x: 3, y: ["a", "b"]))
    }

    /// A tag read first, and then the other members as another type: what's left of the object, once.
    @Test func `the rest of an object`() throws {
        let text = Array(#"{"case":"foo","label":1,"other":2}"#.utf8)
        var reader = JSONReader()

        func rest<Value>(_ read: (consuming JSONNodeDeserializer) throws(DeserializationError) -> Value) throws -> Value {
            var object = try JSONNodeDeserializer(reader.read(text.span.bytes)).beginStruct()
            #expect(try object.nextKey() == "case")
            #expect(try object.nextValue().deserialize(String.self) == "foo")
            let value = try read(object.remainingFieldsDeserializer())
            #expect(try object.nextKey() == nil)
            return value
        }

        let expected = "\(JSONPrimitive.dictionary([("label", 1), ("other", 2)].map { ($0.0, .number(JSONPrimitive.Number(extendedPrecisionRepresentation: "\($0.1)"))) }))"
        #expect(try expected == "\(rest { value throws(DeserializationError) in try value.deserializeJSONPrimitive() })")
        #expect(try expected == "\(rest { value throws(DeserializationError) in try JSONPrimitive.deserialize(from: value) })")
        #expect(try rest { value throws(DeserializationError) in try value.deserialize(Names.self) }.names == ["label", "other"])
        #expect(try rest { value throws(DeserializationError) in try value.deserialize([String: Int].self) } == ["label": 1, "other": 2])
    }

    /// The library asks for the path of each `Float16`, wrong or not.
    @Test(.timeLimit(.minutes(1))) func `a large array whose elements ask for their paths`() throws {
        let count = 50000, text = Array(("[" + String(repeating: "1.5,", count: count) + "2]").utf8)
        var reader = JSONReader()
        #expect(try reader.deserialize([Float16].self, from: text.span.bytes) == Array(repeating: 1.5, count: count) + [2])
    }

    @Test func `where an error is`() {
        var reader = JSONReader()
        let text = Array(#"{"name":"n","values":[[1],[2,"3"]]}"#.utf8)
        do throws(DeserializationError) {
            _ = try reader.deserialize(Inner.self, from: text.span.bytes)
            Issue.record("A string was read as a number")
        } catch {
            #expect(error.structurePath?.components.map(\.description) == ["values", "Index 1", "Index 1"])
        }
    }
}
