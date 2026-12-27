import Bytes
import BytesJSON
import BytesTestSupport
import Testing

@Suite struct JSONTests {
    private func parse(_ text: String, maximumDepth: Int = 128) throws(JSONReadingError) -> JSONValue {
        try JSONValue(json: Array(text.utf8).span.bytes, maximumDepth: maximumDepth)
    }

    private func read(_ text: [UInt8], _ invalidText: JSONValue.InvalidText = .rejected) throws(JSONReadingError) -> JSONValue { try JSONValue(json: text.span.bytes, invalidText: invalidText) }

    private func write(_ value: JSONValue, _ style: JSONValue.Style = .compact) -> String { String(decoding: value.json(style), as: UTF8.self) }

    @Test func `values of every kind are read`() throws {
        let value = try parse(#" { "a" : [1, -2.5e3, true, false, null, "x\n\"\\\/\b\f\r\t"] , "b":{}, "c":[ ] } "#)
        #expect(value == ["a": [1, -2500.0, true, false, .null, "x\n\"\\/\u{8}\u{C}\r\t"], "b": [:], "c": []])
        #expect(value["a"]?.array?[1].integer == -2500)
        #expect(value["a"]?.array?[0].double == 1)
        #expect(value["missing"] == nil && value["b"]?["c"] == nil && value["c"]?["d"] == nil)
    }

    @Test(arguments: [
        ("0", .integer(0)), ("-0", .integer(0)), ("9223372036854775807", .integer(.max)), ("-9223372036854775808", .integer(.min)),
        ("9223372036854775808", .double(9_223_372_036_854_775_808)), ("1.5", .double(1.5)), ("1e2", .double(100)), ("1E-2", .double(0.01)), ("0.25e+1", .double(2.5)),
    ] as [(String, JSONValue)])
    func numbers(_ text: String, _ value: JSONValue) throws { #expect(try parse(text) == value) }

    @Test(arguments: [
        "01", "-", "1.", ".5", "1e", "1e+", "+1", "0x1", "1 2", "tru", "nul", "True", "[1,]", "[,1]", "{,}", #"{"a"}"#, #"{"a":}"#, #"{"a":1,}"#, "{1:2}", "[1 2]", "[", "]", "{", "",
        " ", #"""#, #""a"#, "\"\n\"", #""\x""#, #""\u12"#, #""\u12G4""#, #""\ud800""#, #""\ud800\u0041""#, #""\udc00""#, "[1]]", "{}x", "NaN", "Infinity", "//1", "-01", "- 1",
    ])
    func `what isn't JSON is refused`(_ text: String) { #expect(throws: JSONReadingError.self) { _ = try parse(text) } }

    @Test func `text cut anywhere is refused, as cut short or invalid`() {
        let text = #"{"ab":[1.5e3,true,null,"\u00e9\ud83d\ude00é"],"c":{"d":-7}}"#, bytes = Array(text.utf8)
        for count in 0..<bytes.count {
            #expect { _ = try read(Array(bytes[..<count])) } throws: { ($0 as? JSONReadingError)?.reason == .text(.insufficientData) }
        }
    }

    @Test func `escapes name scalars`() throws {
        #expect(try parse(#""\u0041\u00e9\u20AC\ud83d\ude00\u0000""#) == "Aé€😀\0")
    }

    @Test func `bytes that aren't UTF-8 are refused or repaired`() throws {
        let text = [UInt8(ascii: "\""), 0x61, 0xFF, 0x62, UInt8(ascii: "\"")]
        #expect { _ = try read(text) } throws: { ($0 as? JSONReadingError)?.reason == .text(.invalidValue) }
        #expect(try read(text, .repaired) == "a\u{FFFD}b")
    }

    /// Integers of every type into a value and back out.
    @Test func integers() {
        #expect(JSONValue(5) == .integer(5) && JSONValue(UInt8(5)) == 5 && JSONValue(Int64.min) == .integer(.min) && JSONValue(UInt64(Int64.max)) == .integer(.max))
        #expect(JSONValue(UInt64.max) == .double(0x1p64) && JSONValue(Int128.min) == .double(-0x1p127))
        var object = JSONObject()
        let count = 7
        object.append("count", count)
        object.append("literal", 1)
        object.append("fraction", 1.5)
        #expect(object == ["count": 7, "literal": 1, "fraction": 1.5])
        #expect(JSONValue.integer(300).integer(as: UInt8.self) == nil && JSONValue.integer(-1).integer(as: UInt.self) == nil && JSONValue.integer(.max).integer(as: Int64.self) == .max)
        #expect(JSONValue.double(1e3).integer(as: Int.self) == 1000 && JSONValue.double(-0.0).integer(as: UInt8.self) == 0 && JSONValue.double(1.5).integer(as: Int.self) == nil)
        #expect(JSONValue.double(0x1p53 - 1).integer(as: Int.self) == 1 << 53 - 1 && JSONValue.double(-0x1p53).integer(as: Int.self) == nil && JSONValue.double(1e19).integer(as: UInt64.self) == nil)
        #expect(JSONValue.double(.nan).integer(as: Int.self) == nil && JSONValue.double(.infinity).integer(as: Int.self) == nil && JSONValue.string("1").integer(as: Int.self) == nil)
    }

    @Test func `a path's text`() { #expect([JSONPathComponent.name("users"), .index(2), .name("name")].jsonPathText == "users[2].name") }

    @Test func `depth is limited`() throws {
        #expect { _ = try parse("[[[1]]]", maximumDepth: 2) } throws: { ($0 as? JSONReadingError)?.reason == .text(.limitExceeded) }
        #expect(try parse("[[[1]]]", maximumDepth: 3) == [[[1]]])
        #expect { _ = try parse(String(repeating: "[", count: 1_000_000)) } throws: { ($0 as? JSONReadingError)?.reason == .text(.limitExceeded) }
    }

    @Test func `both layouts`() {
        let value: JSONValue = ["a": 1, "b": [1, "x", ["c": true]], "d": [:], "e": []]
        #expect(write(value) == #"{"a":1,"b":[1,"x",{"c":true}],"d":{},"e":[]}"#)
        #expect(write(value, .indented) == "{\n\t\"a\":\t1,\n\t\"b\":\t[1, \"x\", {\n\t\t\t\"c\":\ttrue\n\t\t}],\n\t\"d\":\t{\n\t},\n\t\"e\":\t[]\n}")
    }

    @Test(arguments: [
        (0, "0"), (-3, "-3"), (0.1, "0.1"), (1e10, "10000000000"), (12345.678, "12345.678"), (1.0 / 3, "0.3333333333333333"), (1e300, "1e+300"), (.infinity, "null"), (.nan, "null"),
        (9_007_199_254_740_992, "9007199254740992"), (5e-7, "5e-07"),
    ] as [(Double, String)])
    func `numbers are written`(_ number: Double, _ text: String) { #expect(write(.double(number)) == text) }

    /// The standard library's digits, but for a whole number's `.0`.
    @Test func `numbers are written as the standard library writes them`() {
        var random = SplitMix64(seed: 5), numbers: [Double] = [-0.0, 0x1p53, 0x1p54, 0x1p63, -0x1p63, 0x1p64, 1e16, 1e17, 1e19, 1e20, 1e21, 1e22, .greatestFiniteMagnitude, .leastNonzeroMagnitude]
        for _ in 0..<2000 {
            numbers += [Double(bitPattern: random.next()), Double(random.next() >> (random.next() % 64)), Double(Int64(bitPattern: random.next())) / 1000]
        }
        for number in numbers where number.isFinite {
            let text = number.description
            let expected = Int64(exactly: number).map(String.init) ?? (text.hasSuffix(".0") ? String(text.dropLast(2)) : text)
            #expect(write(.double(number)) == expected)
        }
    }

    @Test func `names are compared as they're written`() throws {
        // é as one scalar and as two: the same `String`, but not the same name.
        var object = try #require(try parse("{\"e\\u0301\":1,\"\\u00e9\":2}").object)
        #expect(object["\u{e9}"] == 2)
        #expect(object["e\u{301}"] == 1)
        object["\u{e9}"] = 3
        #expect(object.members.map(\.value) == [1, 3])
        object["\u{e9}"] = nil
        #expect(object["\u{e9}"] == nil)
        object["\u{e9}"] = 4
        #expect(object.members.map(\.value) == [1, 4])
        #expect(object[""] == nil)
    }

    @Test func `strings are escaped, and bytes that aren't text can still be read`() {
        #expect(write("a\"\\\n\u{1}é😀\u{7F}") == #""a\"\\\n\u0001é😀"# + "\u{7F}\"")
        var output: [UInt8] = []
        let bytes: [UInt8] = [0x61, 0xFF, 0xC3, 0xA9, 0xC3, 0xED, 0xA0, 0x80, 0xE0, 0x80, 0x80, 0xF4, 0x90, 0x80, 0x80, 0xF0, 0x9F, 0x98, 0x80, 0xE2, 0x82]
        output.append(jsonEscaping: bytes.span.bytes)
        #expect(String(validating: output, as: UTF8.self) == #"a\u00ffé\u00c3\u00ed\u00a0\u0080\u00e0\u0080\u0080\u00f4\u0090\u0080\u0080😀\u00e2\u0082"#)
    }

    @Test func `what's written reads back`() throws {
        var random = SplitMix64(seed: 7)
        func value(_ depth: Int) -> JSONValue {
            switch Int.random(in: 0..<(depth == 0 ? 5 : 7), using: &random) {
            case 0: .null
            case 1: .bool(.random(using: &random))
            case 2: .integer(.random(in: .min ... .max, using: &random))
            case 3: .double(Double.random(in: -1e6..<1e6, using: &random) + 0.0001)
            case 4: .string(String((0..<Int.random(in: 0..<20, using: &random)).map { _ in ["a", "\"", "\\", "\n", "é", "😀", "\0", "/"].randomElement(using: &random)! as Character }))
            case 5: .array((0..<Int.random(in: 0..<5, using: &random)).map { _ in value(depth - 1) })
            default: .object((0..<Int.random(in: 0..<5, using: &random)).reduce(into: JSONObject()) { object, index in object.append("k\(index)", value(depth - 1)) })
            }
        }
        for _ in 0..<500 {
            let original = value(4)
            for style in [JSONValue.Style.compact, .indented] {
                #expect(try read(original.json(style)) == original)
            }
        }
    }

    @Test func `members keep their order, and are found, replaced, and removed by name`() throws {
        var object: JSONObject = ["b": 1, "a": 2]
        object["c"] = 3
        object["b"] = 4
        object["a"] = nil
        object["z"] = nil
        #expect(object == ["b": 4, "c": 3])
        #expect(try parse(#"{"a":1,"a":2}"#)["a"] == 1)
    }
}
