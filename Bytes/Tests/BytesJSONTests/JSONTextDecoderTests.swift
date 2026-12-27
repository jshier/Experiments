import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// What both decoders make of a text: the value, or which error, where, and with which key.
private enum Decoded<Value: Equatable>: Equatable {
    case value(Value)
    case failure(kind: String, path: [String])

    init(_ decode: () throws -> Value) {
        do {
            self = try .value(decode())
        } catch {
            func path(_ context: DecodingError.Context, _ key: any CodingKey? = nil) -> [String] {
                (context.codingPath + (key.map { [$0] } ?? [])).map { $0.intValue.map { "\($0)" } ?? $0.stringValue }
            }
            self = switch error as? DecodingError {
            case let .typeMismatch(_, context): .failure(kind: "mismatch", path: path(context))
            case let .valueNotFound(_, context): .failure(kind: "null", path: path(context))
            case let .keyNotFound(key, context): .failure(kind: "missing", path: path(context, key))
            case let .dataCorrupted(context): .failure(kind: "corrupted", path: path(context))
            default: .failure(kind: "\(error)", path: [])
            }
        }
    }

    /// Whether this is what `JSONDecoder` makes of it, which doesn't say where a number is that doesn't fit.
    func isLike(_ foundation: Decoded) -> Bool {
        if case .failure("corrupted", _) = self, foundation == .failure(kind: "corrupted", path: []) { return true }
        return self == foundation
    }
}

@Suite struct JSONTextDecoderTests {
    private static func check<T: Decodable & Equatable>(_ type: T.Type, _ text: String, snakeCase: Bool = false, _ location: SourceLocation = #_sourceLocation) {
        let foundation = JSONDecoder()
        var decoder = JSONTextDecoder()
        if snakeCase {
            foundation.keyDecodingStrategy = .convertFromSnakeCase
            decoder.nameStyle = .fromSnakeCase
        }
        let bytes = Array(text.utf8), ours = Decoded { try decoder.decode(type, from: bytes.span.bytes) }, theirs = Decoded { try foundation.decode(type, from: Data(bytes)) }
        #expect(ours.isLike(theirs), "\(text.prefix(200)) as \(type): \(ours), not \(theirs)", sourceLocation: location)
    }

    // MARK: Scalars

    static let numbers = [
        "0", "-0", "1", "-1", "127", "128", "-128", "-129", "255", "256", "32767", "32768", "65535", "65536", "2147483647", "2147483648", "-2147483649", "4294967295", "4294967296",
        "999999999", "1234567890123456", "12345678901234567", "123456789012345678", "-123456789012345678", "9223372036854775807", "9223372036854775808", "-9223372036854775808",
        "-9223372036854775809", "18446744073709551615", "18446744073709551616", "1.0", "1.5", "1e2", "1E+2", "100e-2", "1e-1", "0.0", "1e400", "-1e400", "0.1",
        "3.4028235e38", "3.4028236e38", "1.17549435e-38", "1e-45", "16777217", "16777217.0", "null", "true", "false", "\"1\"", "[]", "{}", "[1]",
    ]

    @Test(arguments: numbers) func `scalars, as every type`(_ text: String) {
        func check<T: Decodable & Equatable>(_ type: T.Type) {
            for text in [text, " \(text) ", String(repeating: " ", count: 40) + text + String(repeating: " ", count: 40)] { Self.check(type, text) }
            for text in ["[\(text)]", "[  \(text)  , \(text)]"] { Self.check([T].self, text) }
            Self.check([T?].self, "[\(text),\(text),null]")
            Self.check([String: T].self, #"{"a":\#(text)}"#)
            Self.check([String: T?].self, #"{"a":\#(text),"b":null}"#)
        }
        check(Int.self)
        check(Int8.self)
        check(Int16.self)
        check(Int32.self)
        check(Int64.self)
        check(UInt.self)
        check(UInt8.self)
        check(UInt16.self)
        check(UInt32.self)
        check(UInt64.self)
        // (`JSONDecoder` says of a null that it isn't a `Bool`, but of all other types that there's no value.)
        if text != "null" { check(Bool.self) }
        check(String.self)
    }

    /// Where `JSONDecoder` isn't followed (macOS 27.3): it takes `[1,]`, reads what's smaller than any `Double` as the integer 0, and refuses `0e5` and `1e-400` as `Double`s.
    @Test func `what JSONDecoder has otherwise`() {
        func read<T: Decodable & Equatable>(_ type: T.Type, _ text: String) -> Decoded<T> {
            let bytes = Array(text.utf8)
            return Decoded { try JSONTextDecoder().decode(type, from: bytes.span.bytes) }
        }
        #expect(read([Int].self, "[1,]") == .failure(kind: "corrupted", path: []))
        #expect(read([Int].self, "[1e-400]") == .failure(kind: "corrupted", path: ["0"]))
        #expect(read([Double].self, "[0e5,1e-400,-1e-400]") == .value([0, 0, 0]))
        #expect(read([Bool].self, "[null]") == .failure(kind: "null", path: ["0"]))
    }

    @Test(arguments: numbers) func `floating point, to the bit`(_ text: String) {
        let bytes = Array("[\(text)]".utf8)
        let doubles = Decoded { try JSONTextDecoder().decode([Double].self, from: bytes.span.bytes).map(\.bitPattern) }
        #expect(doubles.isLike(Decoded { try JSONDecoder().decode([Double].self, from: Data(bytes)).map(\.bitPattern) }))
        let floats = Decoded { try JSONTextDecoder().decode([Float].self, from: bytes.span.bytes).map(\.bitPattern) }
        #expect(floats.isLike(Decoded { try JSONDecoder().decode([Float].self, from: Data(bytes)).map(\.bitPattern) }))
    }

    /// Integers keep every digit, however they're written.
    @Test func `whole numbers past 2^53`() {
        func read<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
            let bytes = Array(text.utf8)
            return try? JSONTextDecoder().decode(type, from: bytes.span.bytes)
        }
        #expect(read(Int.self, "123456789012345678.0") == 123_456_789_012_345_678)
        #expect(read(Int.self, "1234567890.12345678e8") == 123_456_789_012_345_678)
        #expect(read(Int.self, "-9223372036854775808.000") == .min)
        #expect(read(Int.self, "9223372036854775808.0") == nil)
        #expect(read(UInt64.self, "184467440737095516150e-1") == .max)
        #expect(read(UInt64.self, "-0.0e9") == 0)
        #expect(read(UInt64.self, "-1") == nil)
        #expect(read(Int128.self, "-170141183460469231731687303715884105728") == .min)
        #expect(read(Int128.self, "170141183460469231731687303715884105728") == nil)
        #expect(read(UInt128.self, "340282366920938463463374607431768211455") == .max)
        #expect(read(Int128.self, "1e30") == 1_000_000_000_000_000_000_000_000_000_000)
        #expect(read(Int.self, "0e999999999999999999999999") == 0)
        #expect(read(Int.self, "1e999999999999999999999999") == nil)
        #expect(read(Int.self, "1" + String(repeating: "0", count: 5000) + "e-5000") == 1)
        #expect(read(Int8.self, "0." + String(repeating: "0", count: 5000) + "12e5002") == 12)
        #expect(read(Int8.self, "1.27e2") == 127 && read(Int8.self, "1.28e2") == nil && read(Int8.self, "-1.28e2") == -128)
    }

    /// Next to what's halfway between two floats, on both sides and at it, by more digits than a double has.
    @Test func `the nearest float`() throws {
        var random = SplitMix64(seed: 7)
        var floats: [Float] = [0, .leastNonzeroMagnitude, .leastNormalMagnitude, Float.leastNormalMagnitude.nextDown, 1, 16_777_216, .greatestFiniteMagnitude]
        while floats.count < 400 {
            let float = Float(bitPattern: UInt32(truncatingIfNeeded: random.next()) & 0x7FFF_FFFF)
            if float.isFinite { floats.append(float) }
        }
        for float in floats {
            // Exact: 25 bits, and all of a double's digits after the point.
            let half = Double(float) + Double(float.ulp) / 2, digits = String(format: "%.160f", half)
            let even = float.bitPattern & 1 == 0 ? float : float.nextUp
            var below = Array(digits.utf8)
            // One off the last digit that isn't 0, and nines after it: nearer to the half than any double.
            let last = try #require(below.lastIndex { $0 != UInt8(ascii: "0") && $0 != UInt8(ascii: ".") })
            below[last] -= 1
            for index in below[(last + 1)...].indices where below[index] == UInt8(ascii: "0") { below[index] = UInt8(ascii: "9") }
            for (text, expected) in [(digits, even), (digits + "1", float.nextUp), (String(decoding: below, as: UTF8.self) + "9", float)] {
                let bytes = Array("[\(text),-\(text)]".utf8)
                let read = Decoded { try JSONTextDecoder().decode([Float].self, from: bytes.span.bytes) }
                #expect(read == (expected.isFinite ? .value([expected, -expected]) : .failure(kind: "corrupted", path: ["0"])), "\(text)")
            }
        }
    }

    // MARK: Types

    private struct Everything: Codable, Equatable {
        struct Inner: Codable, Equatable {
            var name: String
            var values: [[Double]]
        }

        enum Choice: String, Codable { case one, two }
        enum Shape: Codable, Equatable {
            case circle(radius: Double)
            case square(Int, Int)
            case point
        }

        var a: Int
        var b: String?
        var c: [Inner]
        var d: [String: Inner]
        var e: Choice
        var f: [Shape]
        var g: [Int: String]
        var h: Set<Int8>
        var i: Bool?
        var averyLongNameThatIsNoSmallString: Float
    }

    private static let everything = #"""
    {"b":"x\ny","a":7,"unknown":[{"a":[1,{"b":2}]}],"d":{"k\u0065y":{"name":"é","values":[[1,2.5],[]]}},"c":[{"values":[],"name":""},{"name":"日本語","values":[[0]]}],
     "e":"two","f":[{"circle":{"radius":1.5}},{"square":{"_0":1,"_1":2}},{"point":{}}],"g":{"1":"one","-2":"two"},"h":[1,2,3],"i":null,"averyLongNameThatIsNoSmallString":1e3}
    """#

    @Test func `a type with everything in it`() {
        Self.check(Everything.self, Self.everything)
        let bytes = Array(Self.everything.utf8)
        #expect(throws: Never.self) { _ = try JSONTextDecoder().decode(Everything.self, from: bytes.span.bytes) }
    }

    /// Each value in turn made another: the same errors, at the same places.
    @Test func `wrong values, missing members, and nulls`() {
        for (old, new) in [
            (#""a":7"#, #""a":"7""#), (#""a":7,"#, ""), (#""a":7"#, #""a":null"#), (#""b":"x\ny""#, #""b":3"#), (#""b":"x\ny","#, ""), ("[1,2.5]", "[1,null]"), ("[1,2.5]", "[1,[]]"),
            ("[0]", "0"), (#""name":"é","#, ""), (#""name":"日本語","#, ""), (#""two""#, #""three""#), (#""two""#, "2"), (#"{"point":{}}"#, #"{"line":{}}"#), (#"{"point":{}}"#, "{}"),
            (#""_1":2"#, #""_2":2"#), ("[1,2,3]", "[1,200,3]"), ("[1,2,3]", #"{"1":2}"#), ("1e3", "1e39"), (#""-2":"two""#, #""2":2"#), (#""i":null"#, #""i":0"#),
        ] {
            let text = Self.everything.replacing(old, with: new, maxReplacements: 1)
            #expect(text != Self.everything)
            Self.check(Everything.self, text)
        }
    }

    @Test(arguments: ["", "{", "[1,,2]", #"{"a":1"#, "\u{0}", "nul"]) func `what isn't JSON`(_ text: String) {
        Self.check([Int].self, text)
        #expect(throws: DecodingError.self) { _ = try JSONTextDecoder().decode([Int].self, from: Array(text.utf8).span.bytes) }
    }

    @Test func `names in any order, twice, and with escapes`() {
        struct Three: Codable, Equatable { var one: Int, two: Int?, three: Int }
        for text in [
            #"{"one":1,"two":2,"three":3}"#, #"{"three":3,"two":2,"one":1}"#, #"{"two":2,"three":3,"one":1}"#, #"{"one":1,"one":5,"three":3,"three":6}"#, #"{"x":0,"one":1,"y":[],"three":3}"#,
            #"{"\u006fne":1,"thr\u0065e":3}"#, #"{"\u006fne":1,"one":2,"thr\u0065e":3}"#, #"{"three":3}"#, #"{"one":1,"three":3,"two":null}"#, "{}", #"{"One":1,"three":3}"#,
        ] { Self.check(Three.self, text) }
        // (Longer than a small string, and not ASCII: `é` whole and in two.)
        struct Accents: Codable, Equatable {
            enum CodingKeys: String, CodingKey { case short = "é", long = "un nom très long, avec des accents" }
            var short: Int, long: Int
        }
        for text in [#"{"é":1,"un nom très long, avec des accents":2}"#, #"{"un nom très long, avec des accents":2,"\u00e9":1}"#, #"{"é":1,"un nom tres long, avec des accents":2}"#] {
            Self.check(Accents.self, text)
        }
    }

    @Test func `snake case`() {
        struct Names: Codable, Equatable { var oneTwo: Int?, _private: Int?, url: Int?, aB: Int?, threeFourFive_: Int?, map: [String: Int]? }
        for text in [
            #"{"one_two":1,"_private":2,"url":3,"a_b":4,"three_four_five_":5}"#, #"{"oneTwo":1}"#, #"{"one__two":1}"#, #"{"ONE_TWO":1}"#, #"{"a_B":1}"#, #"{"_":1,"__":2,"":3}"#,
            #"{"map":{"one_two":1,"a_b_c":2}}"#,
        ] { Self.check(Names.self, text, snakeCase: true) }
        Self.check([String: [String: Int]].self, #"{"one_two":{"three_four":1}}"#, snakeCase: true)
        Self.check([String: Names].self, #"{"one_two":{"one_two":1}}"#, snakeCase: true)
    }

    /// Letters after digits and signs, too, become large.
    @Test func `snake case, name by name`() throws {
        struct AnyKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue _: Int) { nil }
        }
        struct Names: Decodable, Equatable {
            let names: [String]
            init(from decoder: any Decoder) throws { names = try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue).sorted() }
        }
        for name in ["one_2nd", "one_1a2b", "one_foo-bar", "one_foo.bar", "one_ßa", "one_don't", "one_don’t", "one_2'nd", "one_a\u{AD}b", "_a_BC_", "é_école_ÉCOLE", "a_日b", "a_\u{1C6}x", "__", "a", "aB_cD"] {
            Self.check(Names.self, "{\"\(name)\":1}", snakeCase: true)
        }
    }

    /// Equal by Unicode's rules in other bytes, a name is the same, and its first value counts whatever was read before.
    @Test func `names that are equal in other bytes`() throws {
        struct Two: Codable, Equatable {
            enum CodingKeys: String, CodingKey { case z, accented = "a\u{E9}b" }
            var z: Int, accented: Int
        }
        for text in ["{\"ae\u{301}b\":1,\"z\":2,\"a\u{E9}b\":3}", "{\"z\":2,\"a\u{E9}b\":3,\"ae\u{301}b\":1}", "{\"ae\\u0301b\":1,\"z\":2,\"a\u{E9}b\":3}"] { Self.check(Two.self, text) }
        // (Not so for a key of ASCII, which JSONDecoder finds as the Kelvin sign: RFC 8259 compares names by their characters' codes.)
        for name in ["\u{212A}", "\\u212a"] {
            struct Kelvin: Decodable { var K: Int? }
            #expect(try JSONTextDecoder().decode(Kelvin.self, from: Array("{\"\(name)\":1}".utf8).span.bytes).K == nil)
        }
    }

    // MARK: Large texts

    /// What takes the square of a text's length in time doesn't end here: members in any order, one name twice, errors in every element, counts, and paths.
    @Test(.timeLimit(.minutes(2))) func `large objects and arrays, read in the worst ways`() throws {
        let count = 50000
        func read<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
            let bytes = Array(text.utf8)
            return try JSONTextDecoder().decode(type, from: bytes.span.bytes)
        }
        let members = (0..<count).map { "\"k\($0)\":\($0)" }.joined(separator: ",")
        for (text, first) in [("{\(members),\"k0\":-1}", 0), ("{\"k7\":-1,\(members)}", -1)] {
            let dictionary = try read([String: Int].self, text)
            #expect(dictionary.count == count && dictionary["k0"] == 0 && dictionary["k7"] == (first == 0 ? 7 : -1) && dictionary["k\(count - 1)"] == count - 1)
        }
        struct Key: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue _: Int) { nil }
        }
        struct Backwards: Decodable {
            var sum = 0
            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: Key.self)
                for key in container.allKeys.reversed() { sum += try container.decode(Int.self, forKey: key) }
                #expect(!container.contains(Key(stringValue: "k")))
            }
        }
        #expect(try read(Backwards.self, "{\(members)}").sum == count * (count - 1) / 2)
        enum Either: Decodable, Equatable {
            case number(Int), text(String)
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                do { self = try .number(container.decode(Int.self)) } catch { self = try .text(container.decode(String.self)) }
            }
        }
        #expect(try read([Either].self, "[" + String(repeating: "\"x\",", count: count) + "1]") == Array(repeating: .text("x"), count: count) + [.number(1)])
        struct Counted: Decodable {
            var sum = 0
            init(from decoder: any Decoder) throws {
                var container = try decoder.unkeyedContainer()
                while let count = container.count, container.currentIndex < count { sum += try container.decode(Int.self) }
            }
        }
        #expect(try read(Counted.self, "[" + String(repeating: "1,", count: count) + "1]").sum == count + 1)
    }

    /// Paths found from the start and from the table, for every value there is.
    @Test func `paths to all values`() throws {
        var documents = Documents(seed: 11)
        for _ in 0..<60 {
            let text = Array("[\(documents.value(5)),{\"a\":[0,{\"b\\n\":[]}],\"a\":2}]".utf8)
            var early = JSONReader(), late = JSONReader()
            let first = try early.read(text.span.bytes), second = try late.read(text.span.bytes)
            // (The first way of finding them, by a reader for each.)
            func check(_ first: JSONView, _ second: JSONView, _ expected: [JSONPathComponent]) {
                #expect(first.path == expected && second.path == expected)
                var (elements, others, index) = (first.elements, second.elements, 0)
                while let element = elements.next(), let other = others.next() {
                    check(element, other, expected + [.index(index)])
                    index += 1
                }
                var (members, otherMembers) = (first.members, second.members)
                while let member = members.next(), let other = otherMembers.next() {
                    check(member.value, other.value, expected + [.name(member.name.string ?? "")])
                    #expect(member.name.path == expected + [.name(member.name.string ?? "")])
                }
            }
            // Past the number after which there's a table.
            var elements = second.elements
            _ = elements.next()
            guard let last = elements.next() else { throw BytesError.invalidValue }
            for _ in 0..<2000 { _ = last.path }
            check(first, second, [])
            check(second, first, [])
        }
    }

    // MARK: Containers used by hand

    private class Base: Decodable {
        let id: Int
        private enum CodingKeys: CodingKey { case id }
    }

    private final class Derived: Base {
        let name: String, extra: Int
        private enum CodingKeys: CodingKey { case name, nested }
        private enum NestedKeys: CodingKey { case extra }

        required init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            var list = try container.nestedUnkeyedContainer(forKey: .nested)
            _ = try list.nestedUnkeyedContainer()
            extra = try list.nestedContainer(keyedBy: NestedKeys.self).decode(Int.self, forKey: .extra)
            #expect(list.isAtEnd && list.count == 2 && list.currentIndex == 2)
            #expect(container.contains(.name) && Set(container.allKeys.map(\.stringValue)) == ["name", "nested"])
            try super.init(from: container.superDecoder())
        }
    }

    @Test func `nested containers and a superclass`() throws {
        let text = Array(#"{"name":"n","super":{"id":4},"nested":[[1],{"extra":5}],"other":0}"#.utf8), value = try JSONTextDecoder().decode(Derived.self, from: text.span.bytes)
        #expect(value.id == 4 && value.name == "n" && value.extra == 5)
    }

    /// A superclass that needs nothing has no member of its own; for one that does, it's missing there.
    @Test func `a superclass that isn't in the text`() {
        final class Sub: Base2, Equatable {
            let x: Int
            enum CodingKeys: CodingKey { case x, other }
            required init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                x = try container.decode(Int.self, forKey: .x)
                #expect(try container.superDecoder(forKey: .other).singleValueContainer().decodeNil())
                try super.init(from: container.superDecoder())
            }

            static func ==(one: Sub, other: Sub) -> Bool { one.x == other.x }
        }
        for text in [#"{"x":1}"#, #"{"x":1,"super":null}"#, #"{"x":1,"super":2}"#, #"{"x":3}"#, #"{"x":4}"#] { Self.check(Sub.self, text) }
    }

    private class Base2: Decodable {
        required init(from decoder: any Decoder) throws {
            // (By what the subclass has: each way to ask for a value that isn't there.)
            let container = try decoder.singleValueContainer()
            #expect(try container.decode(Int?.self) == (container.decodeNil() ? nil : 2))
            if ProcessInfo.processInfo.processIdentifier == 0 { _ = try decoder.unkeyedContainer() }
        }
    }

    @Test func `errors of a superclass that isn't in the text`() {
        struct Outer: Decodable, Equatable {
            var value = 0
            private enum CodingKeys: CodingKey { case value }
            init(from decoder: any Decoder) throws {
                let missing = try decoder.container(keyedBy: CodingKeys.self).superDecoder()
                value = try missing.container(keyedBy: CodingKeys.self).decode(Int.self, forKey: .value)
            }
        }
        Self.check(Outer.self, "{}")
        Self.check(Outer.self, #"{"super":{"value":1}}"#)
    }

    /// The type's own errors aren't the text's.
    @Test func `a type that throws a BytesError`() {
        struct Refusing: Decodable { init(from _: any Decoder) throws { throw BytesError.limitExceeded } }
        #expect(throws: BytesError.limitExceeded) { _ = try JSONTextDecoder().decode(Refusing.self, from: Array("[1]".utf8).span.bytes) }
    }

    /// An object after some of its members have been read.
    @Test func `the rest of an object`() throws {
        struct Rest: Decodable, Equatable {
            var a: Int?, b: Int?, c: Int?
        }
        let text = Array(#"{"a":1,"b":2,"a":3,"c":4}"#.utf8)
        var reader = JSONReader()
        var members = try reader.read(text.span.bytes).members
        for expected in [Rest(a: 1, b: 2, c: 4), Rest(a: 3, b: 2, c: 4), Rest(a: 3, c: 4), Rest(c: 4), Rest()] {
            #expect(try JSONTextDecoder().decode(Rest.self, from: members) == expected)
            #expect(try JSONTextDecoder().decode([String: Int].self, from: members)["a"] == expected.a)
            _ = members.next()
        }
    }

    /// Keeps its decoder, and reads from it when the text is gone.
    private struct Later: Decodable {
        let decoder: any Decoder
        init(from decoder: any Decoder) { self.decoder = decoder }
    }

    @Test func `a decoder that is kept`() throws {
        let later = try { () throws -> Later in
            var text = Array(#"{"skipped":[1,2],"value":[{"name":"kept until later, by a copy","values":[[1,2],[3]]}]}"#.utf8)
            defer { for index in text.indices { text[index] = 0x20 } }
            var reader = JSONReader()
            // (Not `#require`, which takes nothing that can't escape.)
            guard let view = try reader.read(text.span.bytes)["value"] else { throw BytesError.invalidValue }
            return try JSONTextDecoder().decode(Later.self, from: view)
        }()
        #expect(later.decoder.codingPath.isEmpty)
        #expect(try [Everything.Inner](from: later.decoder) == [Everything.Inner(name: "kept until later, by a copy", values: [[1, 2], [3]])])
    }

    @Test func `many decoders that are kept`() throws {
        let later = try { () throws -> [Later] in
            let text = Array(#"{"list":[[0],[1],[2],[3]]}"#.utf8)
            var reader = JSONReader(), kept: [Later] = []
            var elements = try reader.read(text.span.bytes)["list"]!.elements
            while let element = elements.next() { try kept.append(JSONTextDecoder().decode(Later.self, from: element)) }
            // The reader's next text is another, in the same memory.
            _ = try reader.read(Array("[[],[],[],[],[],[],[]]".utf8).span.bytes)
            return kept
        }()
        for (index, later) in later.enumerated() { #expect(try [Int](from: later.decoder) == [index]) }
        #expect(throws: DecodingError.self) { _ = try [String](from: later[3].decoder) }
    }

    @Test func `an array read past its end, and nulls in it`() throws {
        struct Pair: Decodable, Equatable {
            var first: Int?, second: Int
            init(from decoder: any Decoder) throws {
                var container = try decoder.unkeyedContainer()
                first = try container.decodeNil() ? nil : container.decode(Int.self)
                second = try container.decode(Int.self)
            }
        }
        for text in ["[1,2]", "[null,2]", "[1]", "[]", "[null]", "[1,null]"] { Self.check(Pair.self, text) }
    }

    @Test func `conversions, options, and user info`() throws {
        struct Wrapped: Decodable, Equatable { var date: [Date?] }
        let text = Array(#"{"date":[1,null,2]}"#.utf8), key = try #require(CodingUserInfoKey(rawValue: "key"))
        var decoder = JSONTextDecoder()
        decoder.userInfo[key] = 5
        decoder.conversion = { type, value, decoder in
            #expect(decoder.userInfo[key] as? Int == 5)
            return type == Date.self ? value.double.map { Date(timeIntervalSince1970: $0 * 1000) } : nil
        }
        #expect(try decoder.decode(Wrapped.self, from: text.span.bytes) == Wrapped(date: [Date(timeIntervalSince1970: 1000), nil, Date(timeIntervalSince1970: 2000)]))
        decoder.maximumDepth = 1
        #expect(throws: DecodingError.self) { _ = try decoder.decode(Wrapped.self, from: text.span.bytes) }
    }
}
