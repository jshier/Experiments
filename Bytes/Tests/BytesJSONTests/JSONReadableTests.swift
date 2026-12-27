import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Foundation
import Synchronization
import Testing

/// Takes any value and keeps nothing of it: what it accepts is what's JSON.
struct Nothing: JSONReadable, Equatable {
    static func read(from scanner: inout JSONScanner) -> Nothing? { scanner.skipValue() ? Nothing() : nil }
}

/// What a `JSONReadingError` says, to compare with.
struct ReadingFailure: Equatable {
    var reason: JSONReadingError.Reason, offset: Int, path: [JSONPathComponent] = []

    init(reason: JSONReadingError.Reason, offset: Int, path: [JSONPathComponent] = []) {
        self.reason = reason
        self.offset = offset
        self.path = path
    }

    init(_ error: JSONReadingError) { self.init(reason: error.reason, offset: error.offset, path: error.path) }
}

/// `JSONReadable` types against `JSONValue(json:)`, which has another way to read. Every text is read directly before a page that can't be, and directly after one, so that a byte too many crashes.
struct ReadableComparison {
    private let region = GuardedRegion()
    private(set) var problems: [String] = []

    /// `type` read from `text`, at both places.
    mutating func read<Value: JSONReadable>(_: Value.Type = Value.self, _ text: [UInt8], maximumDepth: Int = 128, isSame: (Value, Value) -> Bool) -> Result<Value, JSONReadingError> {
        guard text.count <= region.page else { return Result { () throws(JSONReadingError) in try Value(json: text, maximumDepth: maximumDepth) } }
        let results = [true, false].map { atEnd in
            // Unsafe: a buffer in the region. Safe: it's as long as the text, and the region outlives it.
            let buffer = unsafe region.buffer(text.count, atEnd: atEnd)
            unsafe buffer.copyBytes(from: text)
            return Result { () throws(JSONReadingError) in unsafe try Value(json: RawSpan(_unsafeBytes: UnsafeRawBufferPointer(buffer)), maximumDepth: maximumDepth) }
        }
        switch (results[0], results[1]) {
        case let (.success(first), .success(second)) where isSame(first, second): break
        case let (.failure(first), .failure(second)) where first == second: break
        default: problems.append("\(Self.shown(text)): \(results[0]) at a page's end, \(results[1]) at its start")
        }
        return results[0]
    }

    static func shown(_ text: [UInt8]) -> String { String(decoding: text.prefix(300), as: UTF8.self).debugDescription }

    private mutating func check<Value: JSONReadable & Equatable>(_ text: [UInt8], _ maximumDepth: Int, is expected: Value?) {
        let result = read(Value.self, text, maximumDepth: maximumDepth, isSame: ==)
        if expected != (try? result.get()) { problems.append("\(Self.shown(text)) as \(Value.self): \(result), not \(String(describing: expected))") }
    }

    /// Reads `text` as types that take every text of their kind, and as strings and numbers.
    mutating func check(_ text: [UInt8], maximumDepth: Int = 128) {
        let value = Result { () throws(JSONReadingError) in try JSONValue(json: text.span.bytes, maximumDepth: maximumDepth) }, nothing = read(Nothing.self, text, maximumDepth: maximumDepth, isSame: ==)
        switch (value, nothing) {
        case (.success, .success): break
        case let (.failure(expected), .failure(error)) where error == expected: break
        default: problems.append("\(Self.shown(text)): \(nothing), not \(value)")
        }
        let parsed = try? value.get(), array = parsed?.array
        check(text, maximumDepth, is: array.map { $0.map { _ in Nothing() } })
        check(text, maximumDepth, is: parsed?.object.map { Dictionary($0.members.map { ($0.name, Nothing()) }) { first, _ in first } })
        let strings = array?.compactMap(\.string), numbers = array?.compactMap(\.double)
        check(text, maximumDepth, is: strings?.count == array?.count ? strings : nil)
        check(text, maximumDepth, is: numbers?.count == array?.count && numbers?.allSatisfy(\.isFinite) == true ? numbers : nil)
    }

    mutating func check(_ text: String, maximumDepth: Int = 128) { check(Array(text.utf8), maximumDepth: maximumDepth) }

    /// Reads `text` as `type` and as `JSONTextDecoder` does.
    mutating func check<Value: JSONReadable & Decodable & Equatable>(_ type: Value.Type, _ text: String) {
        let bytes = Array(text.utf8)
        check(bytes, 128, is: try? JSONTextDecoder().decode(type, from: bytes.span.bytes))
    }
}

@Suite struct JSONReadableNumberTests {
    /// Numbers of `count` digits: whole, with a point after each, and with exponents.
    static func numbers(ofDigits count: Int) -> [String] {
        var numbers: [String] = []
        for digits in [String("1234567890123456789012345678901234567890".prefix(count)), String(repeating: "9", count: count), "1" + String(repeating: "0", count: count - 1), String(repeating: "0", count: count)] {
            numbers.append(digits)
            for place in 1..<count { numbers.append("\(digits.prefix(place)).\(digits.dropFirst(place))") }
            for exponent in ["e0", "e1", "E+2", "e-1", "e-3", "e17", "e-22", "e05", "e+005", "e-300", "e290"] { numbers.append(digits + exponent) }
            if count > 1 { numbers.append("\(digits.prefix(1)).\(digits.dropFirst())e\(count - 1)") }
        }
        return numbers + numbers.map { "-" + $0 }
    }

    static func isNumber(_ text: String) -> Bool {
        let digits = text.drop { $0 == "-" }
        return !(digits.first == "0" && digits.dropFirst().first?.isNumber == true)
    }

    /// The `Double` and the `Float` against C's, bit by bit, in the middle of a text and in its last bytes.
    static func problems(_ numbers: [String]) -> [String] {
        var comparison = ReadableComparison(), problems: [String] = []
        for number in numbers {
            let double = strtod(number, nil), float = strtof(number, nil), isNumber = isNumber(number)
            for tail in ["", " ", ",1,2,3,4,5,6,7,8,9,0,1,2,3,4,5,6,7,8,9,0,1,2,3,4,5,6,7,8,9,0,1,2,3,4,5,6,7,8,9,0"] {
                let text = Array("[\(number)\(tail)]".utf8)
                let doubles = try? comparison.read([Double].self, text, isSame: ==).get(), floats = try? comparison.read([Float].self, text, isSame: ==).get()
                if doubles?.first?.bitPattern != (isNumber && double.isFinite ? double.bitPattern : nil) { problems.append("\(number)\(tail): \(String(describing: doubles?.first)), not \(double)") }
                if floats?.first?.bitPattern != (isNumber && float.isFinite ? float.bitPattern : nil) { problems.append("\(number)\(tail): \(String(describing: floats?.first)), not \(float) (Float)") }
            }
        }
        return problems + comparison.problems
    }

    @Test(arguments: 1...25) func `numbers of every number of digits`(_ count: Int) { #expect(Self.problems(Self.numbers(ofDigits: count)).prefix(3).isEmpty) }

    @Test func `floats are rounded once`() {
        // (Halfway between two `Float`s, just above, and just below by less than a `Double` has room for.)
        #expect(Self.problems(["1.00000005960464477539062500000001", "1.000000059604644775390625", "1.00000005960464477539062499999999", "16777217", "16777217.0000000001", "3.4028235677973366e38",
                               "3.4028235677973365e38", "3.4028236e38", "7.006492321624085e-46", "7.0064923216240854e-46", "1e-46", "4.9e-324", "2.4e-324", "1e-400", "1.7976931348623157e308",
                               "1.7976931348623159e308", "1e309", "1e999", "-1e999", "1e99999999999999999999", "1e-99999999999999999999", "0e999", "0.0e99999999999999999999"]).isEmpty)
    }

    static func compareIntegers(_ comparison: inout ReadableComparison, _ number: String) {
        func check<Value: JSONReadable & Decodable & Equatable>(_: Value.Type) {
            comparison.check([Value].self, "[\(number)]")
            comparison.check([Value].self, "[\(number),\(number),0.00000000000000000000,0.0000000000000000000000,0.000000000000000000000]")
            comparison.check([Value?].self, "[null,\(number)]")
            comparison.check([String: Value].self, "{\"a\":\(number)}")
            comparison.check(Value.self, number)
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
    }

    @Test(arguments: [
        "0", "-0", "1", "-1", "127", "128", "-128", "-129", "255", "256", "32767", "32768", "-32768", "-32769", "65535", "65536", "2147483647", "2147483648", "-2147483648", "-2147483649", "4294967295",
        "4294967296", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "-9223372036854775809", "18446744073709551615", "18446744073709551616", "99999999999999999999", "1.0", "1.5",
        "-1.0", "1e3", "1E+2", "100e-2", "1e-1", "0.0", "-0.0", "0e5", "1.25e2", "1.25e1", "1e400", "1e-400", "0e400", "12.0000000000000000000000000", "1.2e1", "1000000000000000000000e-20", "1e19", "1e20",
        "-1e2", "0.1e1", "1.0e000", "1.e1", ".5", "01", "-01", "-", "+1", "1e", "1e+", "--1", "1.", "0x10", "1_0", "Infinity", "NaN", "true", "null", "\"1\"", "[]", "{}", "",
    ])
    func `integers of every type`(_ number: String) {
        var comparison = ReadableComparison()
        Self.compareIntegers(&comparison, number)
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test func `integers of 128 bits`() {
        func read<Value: JSONReadable>(_: Value.Type, _ text: String) -> Value? { try? [Value](json: Array("[\(text)]".utf8)).first }
        for value in [Int128.min, Int128.min + 1, -1 << 64, -1, 0, 1, 1 << 63, 1 << 64, .max] {
            #expect(read(Int128.self, "\(value)") == value)
            if value != 0 { #expect(read(Int128.self, "\(value)0e-1") == value) }
        }
        #expect(read(UInt128.self, "\(UInt128.max)") == .max)
        #expect(read(UInt128.self, "340282366920938463463374607431768211456") == nil)
        #expect(read(UInt128.self, "-1") == nil)
        #expect(read(Int128.self, "170141183460469231731687303715884105728") == nil)
        #expect(read(Int128.self, "-170141183460469231731687303715884105729") == nil)
    }

    /// Every number of digits at every distance from the text's end, the 24 and 64 bytes that are looked at together among them.
    static func compareDigits(_ comparison: inout ReadableComparison, lengths: some Sequence<Int>, leads: some Sequence<Int>) {
        let lengths = Array(lengths)
        for lead in leads {
            for length in lengths {
                let blanks = String(repeating: " ", count: lead), digits = String(repeating: "1", count: length)
                for text in ["[\(blanks)\(digits)]", "[\(blanks)\(digits).\(digits)]", "[\(blanks)-\(digits).5e1]", "[\(blanks)\(digits)\(blanks),0]", "[\(blanks)0.\(digits)e\(digits)]"] { comparison.check(text) }
            }
        }
    }

    @Test func `every number of digits`() {
        var comparison = ReadableComparison()
        Self.compareDigits(&comparison, lengths: 0...80, leads: [0, 1, 40])
        #expect(comparison.problems.prefix(3).isEmpty)
    }
}

@Suite struct JSONReadableStringTests {
    /// The string between the quotes, in the text's last bytes, where 17, 33 and more follow it, and as a name.
    static func compare(_ comparison: inout ReadableComparison, _ content: [UInt8], lead: Int = 0) {
        let start = Array(repeating: UInt8(ascii: " "), count: lead), long = Array(repeating: UInt8(ascii: "x"), count: 70)
        comparison.check(start + Array("[\"".utf8) + content + Array("\"]".utf8))
        comparison.check(start + Array("[\"".utf8) + content + Array("\",\"".utf8) + long + Array("\"]".utf8))
        comparison.check(start + Array("{\"".utf8) + content + Array("\":1}".utf8))
        comparison.check(start + Array("{\"".utf8) + content + Array("\" : \"".utf8) + long + Array("\"}".utf8))
        comparison.check(start + Array("\"".utf8) + content + Array("\"".utf8))
    }

    static func compare(_ comparison: inout ReadableComparison, _ content: String, lead: Int = 0) { compare(&comparison, Array(content.utf8), lead: lead) }

    static func compareLengths(_ comparison: inout ReadableComparison, _ lengths: some Sequence<Int>, leads: some Sequence<Int>) {
        let lengths = Array(lengths)
        for lead in leads {
            for length in lengths {
                let filler = String(repeating: "a", count: length)
                compare(&comparison, filler, lead: lead)
                // (Without an end: the bracket is the last of 16, 32, and more bytes that are looked at together.)
                for text in ["[\"\(filler)]", "{\"\(filler)}", "[\"\\n\(filler)]", "[\"\\u00e9\(filler)]"] { comparison.check(String(repeating: " ", count: lead) + text) }
                for piece in ["\\n", "\\u00e9", "\\ud83d\\ude00", "é", "😀", "\\", "\"", "\u{1F}", "\\ud83d"] { compare(&comparison, filler + piece, lead: lead) }
            }
        }
    }

    @Test func `strings of every length`() {
        var comparison = ReadableComparison()
        Self.compareLengths(&comparison, 0...80, leads: [0])
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test(arguments: [
        #"\"\\\/\b\f\n\r\t"#, #"\u0000"#, #"\u0022\u005C\u002f"#, #"\u007F\u0080\u07ff\u0800\uFFFF\uD7FF\uE000"#, #"\uD800\uDC00"#, #"\uDBFF\uDFFF"#, #"\ud83d\ude00\ud83d\ude00\ud83d\ude00"#,
        #"\uD800"#, #"\uDC00"#, #"\uDC00\uD800"#, #"\uDC00\uDC00"#, #"\uDFFF\uDFFF"#, #"\uD800\uD800"#, #"\uD800x"#, #"\uD800\n"#, #"\uD800\u"#, #"\uD800\u0041"#, #"\uDBFF\uE000"#, #"\uD800\\uDC00"#, #"\u"#, #"\u1"#, #"\u12"#, #"\u123"#,
        #"\U0041"#, #"\a"#, #"\0"#, #"\'"#, #"\x41"#, #"\ "#, #"\\\"#, #"\\\\"#, "\\\n", "\\é", "\u{2028}\u{2029}\u{FEFF}\u{7F}",
    ])
    func escapes(_ content: String) {
        var comparison = ReadableComparison()
        for length in [0, 1, 5, 11, 15, 16, 17, 31, 64] {
            let filler = String(repeating: "x", count: length)
            Self.compare(&comparison, filler + content)
            Self.compare(&comparison, content + filler)
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    /// Around the 1 KB that strings with escapes are first put into, and longer.
    @Test func `long strings`() {
        var comparison = ReadableComparison()
        for length in Array(980...1030) + [2047, 4096, 5000] {
            let filler = String(repeating: "x", count: length)
            for content in [filler, filler + #"\n"#, #"\n"# + filler, filler + #"\ud83d\ude00é"#, String(repeating: #"\n"#, count: length / 2)] { comparison.check("[\"\(content)\"]") }
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    /// Every byte where a hexadecimal digit should be, in an escape and in both halves of a pair, in the text's last bytes and before.
    @Test(arguments: [#"\u0041"#, #"\uD83D\uDE00"#]) func `every byte in a digit's place`(_ escape: String) {
        var comparison = ReadableComparison(), content = Array(escape.utf8)
        for index in content.indices {
            let original = content[index]
            for byte in 0...UInt8.max {
                content[index] = byte
                for tail in [#""]"#, #"","xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"]"#] {
                    let text = Array("[\"".utf8) + content + Array(tail.utf8), expected = try? JSONValue(json: text.span.bytes).array?.compactMap(\.string)
                    if (try? comparison.read([String].self, text, isSame: ==).get()) != expected { Issue.record("\(ReadableComparison.shown(text))") }
                }
            }
            content[index] = original
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    /// Each code unit's escape, digits in both cases, against the standard library.
    static func problems(codeUnits: some Sequence<UInt16>) -> [String] {
        var problems: [String] = []
        for unit in codeUnits {
            let digits = String(unit, radix: 16), padded = String(repeating: "0", count: 4 - digits.count) + digits, scalar = Unicode.Scalar(unit)
            for digits in [padded, padded.uppercased()] {
                if (try? String(json: Array("\"\\u\(digits)\"".utf8))) != scalar.map({ String($0) }) { problems.append(digits) }
            }
        }
        return problems
    }

    @Test func `code units`() { #expect(Self.problems(codeUnits: stride(from: 0, through: .max, by: 37)).isEmpty) }

    @Test func `bytes that aren't UTF-8`() {
        var comparison = ReadableComparison()
        for bytes in [[0xFF], [0x80], [0xC3], [0xE2, 0x82], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xC0, 0xAF], [0xF0, 0x9F, 0x98]] as [[UInt8]] {
            for length in [0, 1, 14, 15, 16, 17, 40] {
                Self.compare(&comparison, Array(repeating: 0x78, count: length) + bytes)
                Self.compare(&comparison, bytes + Array(repeating: 0x78, count: length))
            }
            for text in ["[1]", "{}", "1", ""] {
                comparison.check(bytes + Array(text.utf8))
                comparison.check(Array(text.utf8) + bytes)
            }
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }
}

@Suite struct JSONReadableTextTests {
    static let samples = [
        #"{"ab":[1.5e3,true,null,"\u00e9\ud83d\ude00é"],"c":{"d":-7}, "e" : [ ] }"#, #"["\\\"",{"a\\":"\\"},"😀",12345678901234567890,-0.0,false]"#, #"[ "a" , "bcd\n" , "" ]"#, "[0,-1.5,20e+2,1234567890123]", "[]", "{}", #"[{"a":{}},[[]]]"#,
    ]

    /// Texts that a reader which believes its input could read past the end of.
    @Test(arguments: [
        #"["a]"#, "[" + String(repeating: "1", count: 57) + ".11111]", "[1", "[-]", #"["\\]"#, #"["\]"#, "[tru]", "[t]", "[fals]", "[nul]", "[true", #"{"a":}"#, #"{"a":]"#, #"{"a"]"#, #"{"a"}"#, #"{"a]"#, #"{"a\]"#,
        "[1,]", "{,}", "[,]", "[1}", "{]", "[}", "]", "}", "[", "{", "[[", "[{", "[ ", "{ ", "[1 ", "[1,", "[1, ", "[ ]", "{ }", "[1.]", "[1e]", "[1e+]", "[1.e1]", "[-", "[0", "[01]", "[1 2]", "[1]]", "[1],", "[][]", "{}{}", "[1]1",
        "1]", "1,2", "1][2", #"{"a":1,}"#, #"{"a":1 "b":2}"#, #"{"a" 1}"#, #"{"a"::1}"#, "{1:1}", "{a:1}", #"{:1}"#, #"["\u]"#, #"["\u0]"#, #"["\u004]"#, #"["\u0041]"#, #"["\ud83d]"#, #"["\ud83d\]"#, #"["\ud83d\u]"#, #"["\ud83d\ude0]"#,
        #"["\ud83d\ude00]"#, "", " ", "\n\t\r ", "\u{0}", "[\u{0}]", "[1\u{0}]", "[1]\u{0}", "\u{0}[1]", "1", "-0", "1.5", "\"a\"", "\"\"", "\"", "\"]", "\"a]", "\"\\]", "true", "false", "null", "tru", "nul", " 1 ", "\n\"a\"\n", "nulll", "1a", "-", "/**/[1]", "[1]//",
        "\u{FEFF}[]", "[\u{A0}]", "['a']", "[1;2]", #"{"a";1}"#, "[\"a\":1]", "[\u{E9}]", "\u{E9}", "[+1]", "[.5]", "[/]", "[:]", "[(]",
    ])
    func `dangerous ends`(_ text: String) {
        var comparison = ReadableComparison()
        for count in [0, 1, 15, 16, 17, 47, 63, 64] {
            let blanks = String(repeating: " ", count: count)
            comparison.check(blanks + text)
            comparison.check(text + blanks)
            comparison.check("[\(blanks)\(text)]")
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test(arguments: samples) func `cut at every place`(_ sample: String) {
        var comparison = ReadableComparison()
        let text = Array(sample.utf8)
        for count in 0..<text.count {
            #expect(throws: JSONReadingError.self) { _ = try Nothing(json: Array(text[..<count])) }
            comparison.check(Array(text[..<count]))
            // (And with a bracket after the cut, which the reader takes for the text's end.)
            comparison.check(Array(text[..<count]) + [UInt8(ascii: "]")])
            comparison.check(Array(text[..<count]) + [UInt8(ascii: "}")])
        }
        comparison.check(text)
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    static func compare(_ comparison: inout ReadableComparison, _ sample: String, changedTo bytes: some Sequence<UInt8>) {
        var text = Array(sample.utf8)
        let bytes = Array(bytes)
        for index in text.indices {
            let original = text[index]
            for byte in bytes {
                text[index] = byte
                comparison.check(text)
            }
            text[index] = original
        }
    }

    @Test(arguments: samples) func `every byte changed`(_ sample: String) {
        var comparison = ReadableComparison()
        Self.compare(&comparison, sample, changedTo: Array("\"\\{}[]:, 0-.eu\u{1F}\u{0}".utf8) + [0x7F, 0x80, 0xFF])
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    /// Between, in, and after everything.
    @Test func `every control character in every place`() {
        var comparison = ReadableComparison()
        let text = Array(#"{"a" : [ 1.5 ,true,"b\n" , {} ] }"#.utf8)
        for index in 0...text.count {
            for byte in 0..<UInt8(0x20) { comparison.check(Array(text[..<index]) + [byte] + Array(text[index...])) }
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    static func compareBlanks(_ comparison: inout ReadableComparison, _ counts: some Sequence<Int>) {
        for count in counts {
            for blank in [" ", "\n", "\t", "\r"] {
                let blanks = String(repeating: blank, count: count)
                comparison.check(["", "[", "1", ",", "2", "]", ""].joined(separator: blanks))
                comparison.check(["", "[", "\"a\"", ",", "\"b\"", "]", ""].joined(separator: blanks))
                comparison.check(["", "{", "\"a\"", ":", "true", ",", "\"b\"", ":", "[", "]", "}", ""].joined(separator: blanks))
                comparison.check("[\(blanks)")
                comparison.check("[1,\(blanks)]")
                comparison.check("{\"a\"\(blanks)}")
            }
        }
    }

    @Test func `blanks of every length`() {
        var comparison = ReadableComparison()
        Self.compareBlanks(&comparison, 0...80)
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    static func compareDocuments(_ comparison: inout ReadableComparison, count: Int, mutations: Int, seed: UInt64) {
        var documents = Documents(seed: seed)
        for _ in 0..<count {
            var text = Array(documents.value(4).utf8)
            comparison.check(text)
            for _ in 0..<mutations {
                let index = Int(documents.random.next() % UInt64(text.count)), byte = text[index]
                text[index] = Array("\"\\{}[]:,0 \n-.eu".utf8)[Int(documents.random.next() % 15)]
                comparison.check(text)
                text[index] = byte
            }
        }
    }

    @Test func `random documents, whole and with a byte changed`() {
        var comparison = ReadableComparison()
        Self.compareDocuments(&comparison, count: 100, mutations: 4, seed: 7)
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test func `booleans, optionals, and dictionaries`() {
        var comparison = ReadableComparison()
        for text in ["[true,false]", "[true,null]", "[null]", "[]", "[1]", "[\"true\"]", "[True]", "[truefalse]", "[true false]", "true", "false", "null", "{\"a\":true}", "{\"a\":null}", "{\"a\":true,\"a\":false}",
                     "{\"a\":true,\"\\u0061\":1}", "{\"a\":true,\"b\":false,\"a\":[}", "{\"\":true}", "{\"\\u0000\":true}"] {
            comparison.check([Bool].self, text)
            comparison.check([Bool?].self, text)
            comparison.check(Bool.self, text)
            comparison.check(Bool?.self, text)
            comparison.check([String: Bool].self, text)
            comparison.check([String: Bool?].self, text)
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }
}

@Suite struct JSONReadableDepthTests {
    /// `body` on a thread with as much of a stack as Swift Concurrency's have, or another size.
    static func onSmallStack<Value: Sendable>(ofSize size: Int = 512 * 1024, _ body: @escaping @Sendable () -> Value) -> Value? {
        let shared = Shared(body), isDone = DispatchSemaphore(value: 0)
        let thread = Thread {
            shared.run()
            isDone.signal()
        }
        thread.stackSize = size
        thread.start()
        isDone.wait()
        return shared.value
    }

    private final class Shared<Value: Sendable>: Sendable {
        private let body: @Sendable () -> Value
        private let result = Mutex<Value?>(nil)

        init(_ body: @escaping @Sendable () -> Value) { self.body = body }

        func run() {
            let value = body()
            result.withLock { $0 = value }
        }

        var value: Value? { result.withLock { $0 } }
    }

    /// Arrays in arrays.
    struct Arrays: JSONReadable {
        var elements: [Arrays]

        static func read(from scanner: inout JSONScanner) -> Arrays? { [Arrays].read(from: &scanner).map(Arrays.init) }
    }

    /// Objects in objects.
    struct Objects: JSONReadable {
        var members: [String: Objects]

        static func read(from scanner: inout JSONScanner) -> Objects? { [String: Objects].read(from: &scanner).map(Objects.init) }
    }

    /// Texts with `depth` arrays, objects, or both by turns around each other, the innermost empty or with a number.
    static func texts(_ depth: Int, _ content: String) -> [[UInt8]] {
        guard depth > 0 else { return [Array("1".utf8)] }
        return [("[", "]"), (#"{"a":"#, "}"), (#"[{"a":"#, "}]")].enumerated().map { index, brackets in
            let pairs = index == 2 ? depth / 2 : depth, isOdd = index == 2 && depth % 2 == 1
            var last = isOdd ? "[" : ""
            var first = String(repeating: brackets.0, count: pairs)
            // (An empty object has no name before what isn't there.)
            if content.isEmpty, !isOdd, index > 0 { first = String(first.dropLast(4)) }
            last += content + (isOdd ? "]" : "")
            return Array((first + last + String(repeating: brackets.1, count: pairs)).utf8)
        }
    }

    private static func outcome<Value: JSONReadable>(_: Value.Type, _ text: [UInt8], _ maximumDepth: Int) -> JSONReadingError.Reason? {
        do throws(JSONReadingError) {
            _ = try Value(json: text, maximumDepth: maximumDepth)
            return nil
        } catch { return error.reason }
    }

    @Test(arguments: [0, 1, 2, 63, 64, 65, 126, 127, 128, 1000]) func `values gone past`(_ maximum: Int) {
        let problems = Self.onSmallStack {
            var problems: [String] = []
            for content in ["", "1"] {
                for (kind, text) in Self.texts(maximum, content).enumerated() where Self.outcome(Nothing.self, text, maximum) != nil { problems.append("\(kind) of \(maximum) refused") }
                for (kind, text) in Self.texts(maximum + 1, content).enumerated() where Self.outcome(Nothing.self, text, maximum) != .text(.limitExceeded) { problems.append("\(kind) of \(maximum + 1) with \(maximum)") }
                // In one that's read, which counts too, and after another that has been left.
                guard maximum > 0 else { continue }
                for (kind, text) in Self.texts(maximum - 1, content).enumerated() {
                    let twice = Array("[".utf8) + text + Array(",".utf8) + text + Array("]".utf8)
                    if Self.outcome([Nothing].self, twice, maximum) != nil { problems.append("\(kind) twice") }
                }
                for (kind, text) in Self.texts(maximum, content).enumerated() where Self.outcome([Nothing].self, Array("[".utf8) + text + Array("]".utf8), maximum) != .text(.limitExceeded) {
                    problems.append("\(kind) of \(maximum) in an array with \(maximum)")
                }
            }
            return problems
        }
        #expect(problems == [])
    }

    /// (Reading goes deeper by a call for each level, of over 1 KB with an array's first elements: 1000 need more than this stack, and unoptimized 128 do.)
    @Test(arguments: [0, 1, 2, 64, 128, 1000]) func `values read`(_ maximum: Int) {
        // (An unoptimized build's frames are several times as large.)
        let isSmall = maximum <= (isOptimizedBuild ? 128 : 64)
        let reasons = Self.onSmallStack(ofSize: isSmall ? 512 * 1024 : 16 << 20) { () -> [JSONReadingError.Reason?] in
            guard maximum > 0 else { return [nil, nil, Self.outcome(Arrays.self, Array("[]".utf8), 0), Self.outcome(Objects.self, Array("{}".utf8), 0)] }
            return [
                Self.outcome(Arrays.self, Self.texts(maximum, "")[0], maximum), Self.outcome(Objects.self, Self.texts(maximum, "")[1], maximum),
                Self.outcome(Arrays.self, Self.texts(maximum + 1, "")[0], maximum), Self.outcome(Objects.self, Self.texts(maximum + 1, "")[1], maximum),
            ]
        }
        #expect(reasons == [nil, nil, .text(.limitExceeded), .text(.limitExceeded)])
    }

    @Test func `scalars have no depth, and 1000 is the most`() {
        for text in ["1", "\"a\"", " true "] { #expect(Self.outcome(Nothing.self, Array(text.utf8), 0) == nil) }
        #expect(Self.outcome(Nothing.self, Self.texts(1000, "")[0], .max) == nil)
        #expect(Self.outcome(Nothing.self, Self.texts(1001, "")[0], .max) == .text(.limitExceeded))
        #expect(Self.outcome(Nothing.self, Self.texts(1, "")[0], -1) == .text(.limitExceeded))
    }
}

@Suite struct JSONReadableArrayTests {
    /// How many elements there's room for on the stack.
    static func room<Element>(_: Element.Type) -> Int { 1024 / MemoryLayout<Element>.stride }

    static func check<Element: JSONReadable & Equatable>(_: Element.Type, _ element: (Int) -> (String, Element), _ location: SourceLocation = #_sourceLocation) {
        let room = room(Element.self)
        for count in [0, 1, 2, room - 1, room, room + 1, 2 * room, 4 * room - 1, 4 * room, 4 * room + 1, 5 * room, 13 * room + 7] {
            let elements = (0..<count).map(element), text = Array("[\(elements.map(\.0).joined(separator: ","))]".utf8)
            #expect(throws: Never.self, sourceLocation: location) {
                let array = try [Element](json: text)
                #expect(array.count == count && array.elementsEqual(elements.map(\.1)), "\(count) of \(Element.self)", sourceLocation: location)
            }
        }
    }

    @Test func `arrays around the room on the stack`() {
        Self.check(Double.self) { ("\($0).5", Double($0) + 0.5) }
        Self.check(UInt8.self) { ("\($0 % 256)", UInt8($0 % 256)) }
        Self.check(Bool.self) { ($0 % 3 == 0 ? "true" : "false", $0 % 3 == 0) }
        Self.check(String.self) { ("\"\($0)\"", "\($0)") }
        Self.check(String.self) { ("\"a string that needs memory of its own, \($0)\"", "a string that needs memory of its own, \($0)") }
        Self.check([Int].self) { ("[\($0),1]", [$0, 1]) }
        Self.check(Int?.self) { $0 % 2 == 0 ? ("null", nil) : ("\($0)", $0) }
        Self.check([String: [Int?]].self) { ("{\"\($0)\":[null,\($0)]}", ["\($0)": [nil, $0]]) }
        Self.check(Nothing.self) { ("[\($0)]", Nothing()) }
    }

    /// More than the whole room.
    struct Large: JSONReadable, Equatable {
        var value: Int, others = InlineArray<150, Int>(repeating: 7)

        static func read(from scanner: inout JSONScanner) -> Large? { Int.read(from: &scanner).map { Large(value: $0) } }
        static func ==(first: Large, second: Large) -> Bool { first.value == second.value && first.others[149] == second.others[149] }
    }

    @Test func `elements larger than the room`() throws {
        for count in [0, 1, 2, 3, 4, 5, 9, 33] {
            #expect(try [Large](json: Array("[\((0..<count).map { "\($0)" }.joined(separator: ","))]".utf8)) == (0..<count).map { Large(value: $0) })
        }
    }

    /// An element that's counted for as long as it's there.
    final class Counted: JSONReadable {
        final class Count: Sendable {
            let live = Mutex(0)
        }

        @TaskLocal static var count = Count()

        let value: Int
        private let count: Count

        init(_ value: Int) {
            self.value = value
            count = Self.count
            count.live.withLock { $0 += 1 }
        }

        deinit { count.live.withLock { $0 -= 1 } }

        static func read(from scanner: inout JSONScanner) -> Self? { Int.read(from: &scanner).map(Self.init(_:)) }
    }

    @Test func `elements are released when something fails`() {
        let count = Counted.Count(), room = Self.room(Counted.self)
        Counted.$count.withValue(count) {
            for index in [0, 1, room - 1, room, room + 1, 2 * room - 1, 2 * room, 4 * room, 4 * room + 1, 9 * room + 3] {
                let before = (0..<index).map { "\($0)," }.joined()
                func error<Value: JSONReadable>(_: Value.Type, _ text: String) -> ReadingFailure? {
                    do throws(JSONReadingError) {
                        _ = try Value(json: Array(text.utf8))
                        return nil
                    } catch { return ReadingFailure(error) }
                }
                // Another type, not JSON, no comma, no more, too much; and in arrays and objects around it.
                #expect(error([Counted].self, "[\(before)true,1]") == ReadingFailure(reason: .mismatch(expected: "number"), offset: before.utf8.count + 1, path: [.index(index)]))
                #expect(error([Counted].self, "[\(before)1 1]") != nil)
                #expect(error([Counted].self, "[\(before)]") != nil || index == 0)
                #expect(error([Counted].self, "[\(before)1}") != nil)
                #expect(error([Counted].self, "[\(before)1") != nil)
                #expect(error([Counted].self, "[\(before)1]]") != nil)
                #expect(error([Counted?].self, "[null,\(before)true]")?.path == [.index(index + 1)])
                #expect(error([[Counted]].self, "[[1,2],[\(before)true]]")?.path == [.index(1), .index(index)])
                #expect(error([String: [Counted]].self, "{\"a\":[1],\"b\":[\(before)true]}")?.path == [.name("b"), .index(index)])
                #expect(count.live.withLock { $0 } == 0)
                #expect(throws: Never.self) {
                    let array = try [Counted](json: Array("[\(before)1]".utf8))
                    withExtendedLifetime(array) { #expect(array.count == index + 1 && count.live.withLock { $0 } == index + 1) }
                }
                #expect(count.live.withLock { $0 } == 0)
            }
        }
    }
}

@Suite struct JSONReadingErrorTests {
    /// From `[1.5, 2]`: the documentation's.
    struct Point: JSONReadable, Equatable {
        var x, y: Double

        static func read(from scanner: inout JSONScanner) -> Point? {
            guard scanner.beginArray(), let x = Double.read(from: &scanner), scanner.nextElement(), let y = Double.read(from: &scanner), !scanner.nextElement() else {
                return scanner.refuse("a point has two numbers")
            }
            return Point(x: x, y: y)
        }
    }

    private static func error<Value: JSONReadable>(_: Value.Type, _ text: String, maximumDepth: Int = 128) -> ReadingFailure? {
        do throws(JSONReadingError) {
            _ = try Value(json: Array(text.utf8), maximumDepth: maximumDepth)
            return nil
        } catch { return ReadingFailure(error) }
    }

    @Test func `another type`() {
        #expect(Self.error([Int].self, "[\"a\"]") == ReadingFailure(reason: .mismatch(expected: "number"), offset: 1, path: [.index(0)]))
        #expect(Self.error([Double].self, "[1,null]") == ReadingFailure(reason: .mismatch(expected: "number"), offset: 3, path: [.index(1)]))
        #expect(Self.error([String].self, "[ 1]") == ReadingFailure(reason: .mismatch(expected: "string"), offset: 2, path: [.index(0)]))
        #expect(Self.error([Bool].self, "[1]") == ReadingFailure(reason: .mismatch(expected: "boolean"), offset: 1, path: [.index(0)]))
        #expect(Self.error([Bool].self, "[null]") == ReadingFailure(reason: .mismatch(expected: "boolean"), offset: 1, path: [.index(0)]))
        #expect(Self.error([Int].self, "{}") == ReadingFailure(reason: .mismatch(expected: "array"), offset: 0))
        #expect(Self.error([String: Int].self, " []") == ReadingFailure(reason: .mismatch(expected: "object"), offset: 1))
        #expect(Self.error([Int?].self, "[null,\"a\"]") == ReadingFailure(reason: .mismatch(expected: "number"), offset: 6, path: [.index(1)]))
        #expect(Self.error([String: [Int]].self, #"{"a":[],"b\n":[1,true]}"#) == ReadingFailure(reason: .mismatch(expected: "number"), offset: 17, path: [.name("b\n"), .index(1)]))
    }

    @Test func `values by themselves`() {
        #expect(Self.error(Int.self, "\"a\"") == ReadingFailure(reason: .mismatch(expected: "number"), offset: 0))
        #expect(Self.error(String.self, "  1") == ReadingFailure(reason: .mismatch(expected: "string"), offset: 2))
        #expect(Self.error([Int].self, "1") == ReadingFailure(reason: .mismatch(expected: "array"), offset: 0))
        #expect(Self.error(UInt8.self, " 256 ") == ReadingFailure(reason: .outOfRange(type: "UInt8"), offset: 1))
        #expect(Self.error(Int.self, "[1]") == ReadingFailure(reason: .mismatch(expected: "number"), offset: 0))
    }

    @Test func `numbers that don't fit`() {
        #expect(Self.error([UInt8].self, "[1,256]") == ReadingFailure(reason: .outOfRange(type: "UInt8"), offset: 3, path: [.index(1)]))
        #expect(Self.error([UInt].self, "[-1]") == ReadingFailure(reason: .outOfRange(type: "UInt"), offset: 1, path: [.index(0)]))
        #expect(Self.error([Int].self, "[1.5]") == ReadingFailure(reason: .outOfRange(type: "Int"), offset: 1, path: [.index(0)]))
        #expect(Self.error([Double].self, "[0,1e999]") == ReadingFailure(reason: .outOfRange(type: "Double"), offset: 3, path: [.index(1)]))
        #expect(Self.error([Float].self, "[1e39]") == ReadingFailure(reason: .outOfRange(type: "Float"), offset: 1, path: [.index(0)]))
    }

    @Test func `texts that aren't JSON`() {
        for text in ["", "[1", "[1,]", "[tru]", "[1 2]", "[1]x", "[1]]", "nul", "{\"a\"}"] {
            var expected: JSONReadingError?
            do throws(JSONReadingError) { _ = try JSONValue(json: Array(text.utf8)) } catch { expected = error }
            let error = Self.error(Nothing.self, text)
            #expect(expected != nil && error?.reason == expected?.reason && error?.offset == expected?.offset && error?.path == expected?.path, "\(text)")
            #expect(Self.error([Int].self, text.replacing("{\"a\"}", with: "[{\"a\"}]"))?.reason != nil)
        }
        // What was wrong first counts.
        #expect(Self.error([Int].self, "[\"a\",]")?.reason == .mismatch(expected: "number"))
        #expect(Self.error([Int].self, "[1,,\"a\"]")?.reason == .text(.invalidValue))
        #expect(Self.error([[Nothing]].self, "[[],[[]]]", maximumDepth: 2) == ReadingFailure(reason: .text(.limitExceeded), offset: 5, path: [.index(1), .index(0)]))
        #expect(Self.error([[Int]].self, "[[1],[1]]", maximumDepth: 1) == ReadingFailure(reason: .text(.limitExceeded), offset: 1, path: [.index(0)]))
    }

    /// Names are only the same in an object if they're the same `String`s, for which `é` in one character and in two are. (`JSONTextDecoder` takes them for one, too.)
    @Test func `names that are written otherwise`() throws {
        let text = Array("{\"\u{E9}\":1,\"e\u{301}\":2}".utf8)
        #expect(try [String: Int](json: text) == ["\u{E9}": 1])
        #expect(try JSONTextDecoder().decode([String: Int].self, from: text.span.bytes) == ["\u{E9}": 1])
    }

    @Test func `what a type refuses`() throws {
        #expect(try [Point](json: Array("[[1.5,2],[0,-1]]".utf8)) == [Point(x: 1.5, y: 2), Point(x: 0, y: -1)])
        for text in ["[[]]", "[[1]]", "[[1,2,3]]"] {
            let error = try #require(Self.error([Point].self, text))
            #expect(error.reason == .refused("a point has two numbers") && error.path == [.index(0)])
        }
        // (The first reason is the one that's kept.)
        #expect(Self.error([Point].self, "[[1,true]]")?.reason == .mismatch(expected: "number"))
    }

    @Test func descriptions() {
        func description<Value: JSONReadable>(_: Value.Type, _ text: String) -> String? {
            do throws(JSONReadingError) {
                _ = try Value(json: Array(text.utf8))
                return nil
            } catch { return error.description }
        }
        #expect(description([String: [[String: Int]]].self, #"{"a":[{},{"b":true}]}"#) == "no number at a[1].b (byte 14)")
        #expect(description([Int8].self, "[128]") == "a number that Int8 can't hold at [0] (byte 1)")
        #expect(description([Int8].self, "[128") == "not JSON (\(BytesError.insufficientData)) (byte 4)")
        #expect(description(Point.self, "[]")?.hasPrefix("a point has two numbers (byte ") == true)
    }

    // MARK: Types that use the scanner wrongly

    /// Says there's a value whatever happened.
    struct Careless: JSONReadable {
        static func read(from scanner: inout JSONScanner) -> Careless? {
            _ = Int.read(from: &scanner)
            _ = scanner.nextMember()
            _ = scanner.skipValue()
            return Careless()
        }
    }

    /// Reads nothing at all.
    struct Idle: JSONReadable {
        static func read(from _: inout JSONScanner) -> Idle? { Idle() }
    }

    /// Gives up without a reason.
    struct Silent: JSONReadable {
        static func read(from _: inout JSONScanner) -> Silent? { nil }
    }

    /// Takes names and strings that don't end with a quote, from wherever it is.
    struct Greedy: JSONReadable, Equatable {
        var taken = 0

        static func read(from scanner: inout JSONScanner) -> Greedy? {
            var greedy = Greedy()
            for _ in 0..<40 {
                _ = scanner._slot(3, bits: 7)
                _ = scanner._slot(countedBy: 3, bits: 0)
                // (From the end, and from before the start, too.)
                if scanner._takeName("") || scanner._takeName("1]") || scanner._takeName("a") || scanner._takeName("a\"") || scanner._takeString("1]") || scanner._takeString("]") || scanner._takeString("a\":1}") {
                    greedy.taken += 1
                } else { _ = scanner.skipValue() }
            }
            return greedy
        }
    }

    @Test func `types that don't keep to the rules`() {
        for text in ["[1]", "[\"a\"]", "{}", "1", "[1,2]", "[true]"] {
            #expect(Self.error(Careless.self, text) != nil, "\(text)")
            // (`[1,2]` is one of these to it.)
            #expect(Self.error([Careless].self, text) != nil || text == "[1,2]", "\(text)")
            #expect(Self.error(Idle.self, text) != nil)
            #expect(Self.error([Idle].self, text) != nil)
            #expect(Self.error(Silent.self, text) != nil)
            #expect(Self.error([Silent].self, text) != nil)
        }
        var comparison = ReadableComparison()
        for text in ["[1]", "[1,2]", "[[1]", "{\"a\":1}", "[\"a\"]", "[\"a\"", "[\"a", "[]", "[[]]"] { _ = comparison.read(Greedy.self, Array(text.utf8), isSame: ==) }
        #expect(comparison.problems == [])
    }

    /// Containers that are gone past 64 bytes at a time, at every place in a block, with something wrong in them or only after them.
    @Test func `values gone past`() {
        var comparison = ReadableComparison()
        let inner = [
            #""\ud83d\ude00""#, #""\ud83d""#, #""\ud83d\ud83d\ude00""#, #""\ude00""#, #""\ud83dx\ude00""#, #""\u00e9""#, #""\u00e""#, #""\\""#, #""\\\"""#, #""\x""#, "tru", "true", "nullx", "falsey", "false",
            "1.", "1e", "1e5", "-", "-0", "01", "\"\u{1}\"", "[}", "[]", "{}", "{\"a\":[{}]}", "{\"a\"}", "{\"a\":1,}", "[1,]", "1 2", "", "\"é\"",
        ]
        let after = ["", #","\ude00""#, ",tru", ",1 2", ",[}", ",\"\u{1}\"", #","\ud83d\ude00\\",{"a":[true,-1.5e-7]}"#]
        for place in 0..<70 {
            let blanks = String(repeating: " ", count: place)
            for value in inner {
                for rest in after { comparison.check("[[\(blanks)\(value)]\(rest)]") }
                comparison.check("[{\"a\"\(blanks):\(value)}\(after[place % after.count])]")
            }
        }
        for depth in [1, 2, 3, 5] { comparison.check("[[],[[]],{},[{\"a\":[]}]]", maximumDepth: depth) }
        #expect(comparison.problems == [])
    }
}

// MARK: - Bulk

@Suite(.bulk) struct JSONReadableBulkTests {
    @Test(arguments: 0..<16) func `random documents`(_ seed: UInt64) {
        var comparison = ReadableComparison()
        JSONReadableTextTests.compareDocuments(&comparison, count: 2000, mutations: 12, seed: 100 + seed)
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test(arguments: JSONReadableTextTests.samples) func `every byte changed to every other`(_ sample: String) {
        var comparison = ReadableComparison()
        for start in [0, 30, 63] {
            JSONReadableTextTests.compare(&comparison, String(repeating: " ", count: start) + sample, changedTo: 0...255)
            JSONReadableTextTests.compare(&comparison, "[\"\(String(repeating: "x", count: start))\",\(sample),\"\(String(repeating: "x", count: 63 - start))\"]", changedTo: 0...255)
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test(arguments: 0...16) func `every length at every place`(_ part: Int) {
        var comparison = ReadableComparison()
        let leads = stride(from: part, through: 80, by: 17)
        JSONReadableStringTests.compareLengths(&comparison, 0...80, leads: leads)
        JSONReadableNumberTests.compareDigits(&comparison, lengths: 0...80, leads: leads)
        #expect(comparison.problems.prefix(3).isEmpty)
    }

    @Test func `every code unit`() { #expect(JSONReadableStringTests.problems(codeUnits: 0...UInt16.max).isEmpty) }

    /// Random bits, short decimals, and long numbers, as `Double` and `Float`, against C.
    @Test(arguments: 0..<8) func `random numbers`(_ seed: UInt64) {
        var random = SplitMix64(seed: 300 + seed), numbers: [String] = []
        for _ in 0..<20000 {
            let double = Double(bitPattern: random.next()), float = Float(bitPattern: UInt32(truncatingIfNeeded: random.next()))
            if double.isFinite { numbers.append("\(double)") }
            if float.isFinite { numbers.append("\(float)") }
            numbers.append("\(random.next() >> (random.next() % 64)).\(random.next() >> (random.next() % 64))e\(Int(random.next() % 660) - 330)")
            // Halfway between two `Float`s, and next to it.
            let half = Double(float) + Double(float.ulp) / 2
            if half.isFinite, half.magnitude < 1e30, half.magnitude > 1e-10 { numbers += ["\(half)", "\(half.nextUp)", "\(half.nextDown)"] }
        }
        #expect(JSONReadableNumberTests.problems(numbers.map { $0.replacing(".0e", with: "e") }).prefix(3).isEmpty)
    }

    /// JSONTestSuite's, JSON_checker's and simdjson's texts, whole; small ones cut and changed as well.
    @Test(arguments: 0..<8) func `the corpus`(_ part: Int) throws {
        let directory = try TestData.file(set: "json-corpus", name: "README.md").deletingLastPathComponent()
        let files = try ["jsonchecker", "jsonexamples"].flatMap { name in
            try #require(FileManager.default.enumerator(at: directory.appending(path: name), includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension.hasSuffix("json") }
        }
        #expect(files.count > 1000)
        var comparison = ReadableComparison(), random = SplitMix64(seed: 500 + UInt64(part))
        for (index, file) in files.sorted(by: { $0.path < $1.path }).enumerated() where index % 8 == part {
            var text = try Array(Data(contentsOf: file))
            for depth in [128, 1000] { comparison.check(text, maximumDepth: depth) }
            guard text.count < 3000, !text.isEmpty else { continue }
            for depth in [0, 1, 2, 3] { comparison.check(text, maximumDepth: depth) }
            for _ in 0..<500 {
                let place = Int(random.next() % UInt64(text.count)), byte = text[place]
                text[place] = random.next() % 4 == 0 ? UInt8(truncatingIfNeeded: random.next()) : Array("\"\\{}[]:,0 \n-.eu".utf8)[Int(random.next() % 15)]
                comparison.check(text)
                text[place] = byte
                comparison.check(Array(text[..<place]))
            }
        }
        #expect(comparison.problems.prefix(3).isEmpty)
    }
}

/// Types that try one thing and then another, and ones that look ahead.
@Suite struct JSONTryingTests {
    /// The number or the text, tried on a copy, or as `readIfPossible` does.
    private enum Copied: JSONReadable, Equatable {
        case number(Int), text(String)

        static func read(from scanner: inout JSONScanner) -> Copied? {
            var copy = scanner
            if let number = copy.read(Int.self) {
                scanner = copy
                return .number(number)
            }
            return scanner.read(String.self).map(Copied.text)
        }
    }

    private enum Tried: JSONReadable, Equatable {
        case numbers([Int]), texts([String])

        static func read(from scanner: inout JSONScanner) -> Tried? {
            if let numbers = scanner.readIfPossible([Int].self) { return .numbers(numbers) }
            return scanner.read([String].self).map(Tried.texts)
        }
    }

    /// An object whose first member's name says what it is.
    private struct Tagged: JSONReadable, Equatable {
        var name: String, count: Int

        static func read(from scanner: inout JSONScanner) -> Tagged? {
            let name = scanner.lookAhead { scanner in scanner.beginObject() ? scanner.string(scanner.memberName()) : "" }
            return scanner.read([String: [Int]].self).map { Tagged(name: name, count: $0.count) }
        }
    }

    @Test func `a try that fails doesn't count`() throws {
        #expect(try [Copied](json: Array(#"["a",1,"b"]"#.utf8)) == [.text("a"), .number(1), .text("b")])
        #expect(try Copied(json: Array(#""a""#.utf8)) == .text("a"))
        #expect(try JSONLines.read([Copied].self, from: "[\"a\"]\n[2]".utf8.span.bytes) == [[.text("a")], [.number(2)]])
        var stream = JSONStream(.lines)
        stream.append("[\"a\"]\n".utf8.span.bytes)
        #expect(try stream.next([Copied].self) == [.text("a")])
        // What stops the reading is what's reported, not what was tried before.
        #expect { try [Copied](json: Array(#"["a",true]"#.utf8)) } throws: { error in
            (error as? JSONReadingError)?.reason == .mismatch(expected: "string") && (error as? JSONReadingError)?.offset == 5 && (error as? JSONReadingError)?.path == [.index(1)]
        }
        #expect { try [Copied](json: Array(#"["a"] 1]"#.utf8)) } throws: { ($0 as? JSONReadingError)?.reason == .text(.trailingData) && ($0 as? JSONReadingError)?.offset == 6 }
    }

    @Test func `a try leaves the depth as it was`() throws {
        let texts = "[" + Array(repeating: #"["a"]"#, count: 500).joined(separator: ",") + "]"
        #expect(try [Tried](json: Array(texts.utf8)) == Array(repeating: .texts(["a"]), count: 500))
        #expect(throws: JSONReadingError.self) { try [Tried](json: Array("[[1,2],[1,\"a\"]]".utf8)) }
    }

    @Test func `looking ahead leaves the depth as it was`() throws {
        let objects = "[" + Array(repeating: #"{"kind":[1]}"#, count: 500).joined(separator: ",") + "]"
        #expect(try [Tagged](json: Array(objects.utf8), maximumDepth: 3) == Array(repeating: Tagged(name: "kind", count: 1), count: 500))
        #expect { try [Tagged](json: Array(objects.utf8), maximumDepth: 2) } throws: { ($0 as? JSONReadingError)?.reason == .text(.limitExceeded) }
    }

    /// Where a text is wrong, and in what.
    @Test(arguments: [
        ("[1] 2]", 4, BytesError.trailingData, []), ("[1,[2]  ] \n [3]", 12, .trailingData, []), ("[1,2", 4, .insufficientData, []), ("[1,[2]", 6, .insufficientData, []), ("[1,tru]", 6, .invalidValue, [JSONPathComponent.index(1)]),
    ])
    func `places of errors`(_ text: String, _ offset: Int, _ reason: BytesError, _ path: [JSONPathComponent]) {
        #expect { try [JSONChecked](json: Array(text.utf8)) } throws: { error in
            guard let error = error as? JSONReadingError else { return false }
            return error.offset == offset && error.reason == .text(reason) && error.path == path
        }
    }

    /// A stream says the same of its values whether they're read as a type or not.
    @Test func `a stream's errors`() {
        for text in [#"{"a":"#, "[1,2", "[1] 2", "[1,]", "[[[1]]]", "1 2"] {
            for hasEnd in [true, false] {
                var stream = JSONStream(.lines, maximumDepth: 2), typed = JSONStream(.lines, maximumDepth: 2)
                for bytes in [text + (hasEnd ? "\n" : "")] {
                    stream.append(bytes.utf8.span.bytes)
                    typed.append(bytes.utf8.span.bytes)
                }
                stream.finish()
                typed.finish()
                var error: BytesError?, typedError: JSONReadingError.Reason?
                do throws(BytesError) { _ = try stream.next() == nil } catch let thrown { error = thrown }
                do throws(JSONReadingError) { _ = try typed.next(JSONChecked.self) } catch let thrown { typedError = thrown.reason }
                #expect(error != nil && typedError == error.map { .text($0) }, "\(text)")
            }
        }
    }

    /// Keeps the strings' tokens.
    private struct Keeper: JSONVisitor {
        var tokens: [JSONStringToken] = [], strings: [String] = []
        var kept: [JSONStringToken] = []

        mutating func visit(_ string: JSONStringToken, in scanner: borrowing JSONScanner) {
            tokens.append(string)
            for token in kept { strings.append(scanner.string(token)) }
        }
    }

    @Test func `a token of another text`() throws {
        let texts = [#"["\n","aaaaaaaaaaaaaaaaaaaaaaa","\n\n\n\n\n\n\n\n"]"#, #"["\u0041","\u00e9","\ud83d\ude00"]"#, "[\"😀😀😀😀😀\",\"😀é😀é😀é\"]", #"["a","b\"c","😀\\😀"]"#]
        var kept: [JSONStringToken] = []
        for text in texts {
            var keeper = Keeper()
            try keeper.visit(text.utf8.span.bytes)
            kept += keeper.tokens
        }
        for text in texts {
            var keeper = Keeper(kept: kept)
            try keeper.visit(text.utf8.span.bytes)
            for string in keeper.strings { #expect(String(validating: Array(string.utf8), as: UTF8.self) == string) }
        }
    }
}
