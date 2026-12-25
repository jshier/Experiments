import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Testing

/// The reader that works from an index of the text (`JSONValue(indexing:…)`) against the one that goes byte by byte (`JSONValue(scanning:…)`): the same value for
/// every text that's JSON, and for any other the same error from the public reader, which asks the second when the first refuses.
enum Differential {
    typealias Outcome = Result<JSONValue, BytesError>

    /// Doubles compared by their bits: -0 and 0 are different.
    static func areEqual(_ first: JSONValue, _ second: JSONValue) -> Bool {
        switch (first, second) {
        case let (.double(first), .double(second)): first.bitPattern == second.bitPattern
        case let (.array(first), .array(second)): first.count == second.count && zip(first, second).allSatisfy(areEqual)
        case let (.object(first), .object(second)):
            first.members.count == second.members.count && zip(first.members, second.members).allSatisfy { $0.name == $1.name && areEqual($0.value, $1.value) }
        default: first == second
        }
    }

    static func areEqual(_ first: Outcome, _ second: Outcome) -> Bool {
        switch (first, second) {
        case let (.success(first), .success(second)): areEqual(first, second)
        case let (.failure(first), .failure(second)): first == second
        default: false
        }
    }

    /// Reads `text` in every way, and says what's different, if anything is.
    static func problem(_ text: [UInt8], maximumDepth: Int = 128, maximumValueCount: Int = .max, invalidText: JSONValue.InvalidText = .rejected) -> String? {
        // (An array's bytes end where its allocation may: Address Sanitizer and Guard Malloc see a read past them.)
        let scanned = Outcome { () throws(BytesError) in
            try JSONValue(scanning: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
        let indexed = Outcome { () throws(BytesError) in
            try JSONValue(indexing: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
        let read = Outcome { () throws(BytesError) in
            try JSONValue(parsing: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
        let isRight: Bool = switch (scanned, indexed) {
        case (.success, .success), (.failure(.limitExceeded), .failure(.limitExceeded)): areEqual(scanned, indexed)
        // It only has to refuse the text, and not for a limit.
        case let (.failure, .failure(error)): error != .limitExceeded
        default: false
        }
        guard !isRight || !areEqual(scanned, read) else { return nil }
        return "\(String(decoding: text, as: UTF8.self).debugDescription): scanned \(scanned), indexed \(indexed), read \(read)"
    }

    static func problem(_ text: String) -> String? { problem(Array(text.utf8)) }
}

/// Random documents, every kind of value, blank, escape, and character in them.
struct Documents {
    var random: SplitMix64

    init(seed: UInt64) { random = SplitMix64(seed: seed) }

    private mutating func chance(_ count: UInt64) -> Bool { random.next() % count == 0 }

    mutating func blanks() -> String { chance(3) ? String((0..<random.next() % 6).map { _ in [" ", "\n", "\t", "\r"][Int(random.next() % 4)] as Character }) : "" }

    mutating func string() -> String {
        let pieces = ["a", "bc", "defghijklmnop", " ", "{", "}", "[", "]", ":", ",", "\\\"", "\\\\", "\\/", "\\b", "\\f", "\\n", "\\r", "\\t", "\\u0041", "\\u00e9", "\\u20AC",
                      "\\ud83d\\ude00", "\\u0000", "é", "€", "😀", "\u{7F}", "1", "true"]
        return "\"" + (0..<(chance(8) ? random.next() % 80 : random.next() % 8)).map { _ in pieces[Int(random.next() % UInt64(pieces.count))] }.joined() + "\""
    }

    mutating func number() -> String {
        func digits(_ count: UInt64) -> String { String((0..<count).map { _ in Character(Unicode.Scalar(0x30 + UInt8(random.next() % 10))) }) }
        var text = chance(3) ? "-" : ""
        text += chance(4) ? "0" : "\(1 + random.next() % 9)" + digits(random.next() % (chance(8) ? 40 : 19))
        if chance(2) { text += "." + digits(1 + random.next() % (chance(8) ? 40 : 18)) }
        if chance(3) { text += ["e", "E"][Int(random.next() % 2)] + ["", "+", "-"][Int(random.next() % 3)] + digits(1 + random.next() % (chance(8) ? 12 : 2)) }
        return text
    }

    mutating func value(_ depth: Int) -> String {
        let text: String = switch random.next() % (depth == 0 ? 5 : 9) {
        case 0: ["true", "false", "null"][Int(random.next() % 3)]
        case 1, 2: number()
        case 3, 4: string()
        case 5, 6: "[" + (chance(6) ? blanks() : (0..<1 + random.next() % 6).map { _ in value(depth - 1) }.joined(separator: ",")) + "]"
        default:
            "{" + (chance(6) ? blanks() : (0..<1 + random.next() % 6).map { _ in blanks() + string() + blanks() + ":" + value(depth - 1) }.joined(separator: ",")) + "}"
        }
        return blanks() + text + blanks()
    }
}

@Suite struct JSONDifferentialTests {
    /// The problems of `count` random documents, each whole and with a few bytes changed.
    static func problems(documents count: Int, mutations: Int, seed: UInt64) -> [String] {
        var documents = Documents(seed: seed), problems: [String] = []
        for _ in 0..<count {
            var text = Array(documents.value(5).utf8)
            // (A valid one must be read, not only refused alike.)
            if (try? JSONValue(parsing: text.span.bytes)) == nil { problems.append("refused: \(String(decoding: text, as: UTF8.self))") }
            if let problem = Differential.problem(text) { problems.append(problem) }
            for _ in 0..<mutations {
                let index = Int(documents.random.next() % UInt64(text.count)), byte = text[index]
                text[index] = documents.random.next() % 2 == 0 ? Array("\"\\{}[]:,0 \n-.eu".utf8)[Int(documents.random.next() % 15)] : UInt8(truncatingIfNeeded: documents.random.next())
                if let problem = Differential.problem(text) ?? Differential.problem(text, invalidText: .repaired) { problems.append(problem) }
                text[index] = byte
            }
        }
        return problems
    }

    static let samples = [
        #"{"ab":[1.5e3,true,null,"\u00e9\ud83d\ude00é"],"c":{"d":-7}, "e" : [ ] }"#,
        #"["\\\\\"",{"a\\":"\\\\"},"😀\ud83d\ude00", 12345678901234567890, -0.0, false]"#,
        #"{"cpu_util_total":12.034517,"congestion_used":"cubic","streams":[{"id":1,"bytes":11745624064,"end_time":10.000453}]}"#,
    ]

    @Test func `random documents, whole and with a byte changed`() { #expect(Self.problems(documents: 150, mutations: 4, seed: 1).prefix(3).isEmpty) }

    @Test(arguments: samples) func `texts cut at every place`(_ sample: String) {
        let text = Array(sample.utf8)
        for count in 0..<text.count {
            #expect(Differential.problem(Array(text[..<count])) == nil)
            #expect(throws: BytesError.insufficientData) { _ = try JSONValue(parsing: Array(text[..<count]).span.bytes) }
        }
        #expect(Differential.problem(text) == nil)
    }

    /// Every byte replaced by those that mean something and a few that don't. (By every byte: the bulk suite.)
    @Test(arguments: samples) func `every byte changed`(_ sample: String) {
        #expect(Self.changed(sample, to: Array("\"\\{}[]:, \n0-.eut\u{1F}\u{0}".utf8) + [0x7F, 0x80, 0xC3, 0xFF]).prefix(3).isEmpty)
    }

    static func changed(_ sample: String, to bytes: [UInt8]) -> [String] {
        var text = Array(sample.utf8), problems: [String] = []
        for index in text.indices {
            let original = text[index]
            for byte in bytes {
                text[index] = byte
                if let problem = Differential.problem(text) ?? Differential.problem(text, invalidText: .repaired) { problems.append(problem) }
            }
            text[index] = original
        }
        return problems
    }

    /// What the masks carry from one block of 64 bytes, and one chunk of 448, to the next.
    @Test(arguments: [
        #"["\\",1]"#, #"["\\\"",1]"#, #"["\\\\\\\\\\\"\\",1]"#, #"["é€😀é€😀",1]"#, #"["\ud83d\ude00\u0041"]"#, #"[-1234567890.0987654321e-10,1]"#, "[true,false,null]", #"["","",""]"#,
        #"["\\\"]"#, #"["\"]"#, #"[\"a"]"#, #"["a"b]"#, #"[1"a"]"#, "[1 2]", "[tru]", "[nullx]", "[\"\u{1}\"]", "[\"\t\"]", "[1,]", #"["\ud83dx"]"#, #"["\ud83d\n"]"#, "[\\]", "[0 1]", "[01]", "[1.]", "[]]",
    ])
    func `tokens across blocks`(_ sample: String) {
        for start in Array(0..<70) + Array(380..<452) {
            for text in [String(repeating: " ", count: start) + sample, "[\"" + String(repeating: "x", count: start) + "\"," + sample + "]"] {
                #expect(Differential.problem(text) == nil)
                #expect(Differential.problem(text + String(repeating: "\n", count: 64)) == nil)
            }
        }
    }

    @Test func `runs of backslashes`() {
        for count in 0..<140 {
            for start in [0, 1, 61, 62, 63] {
                let text = "[\"" + String(repeating: "x", count: start) + String(repeating: "\\", count: count)
                #expect(Differential.problem(text + "\"]") == nil)
                #expect(Differential.problem(text + "\"\"]") == nil)
                #expect(Differential.problem(text + "n\"]") == nil)
            }
        }
    }

    /// What JSONTestSuite asks, of the texts here not in the other tests: those a reader has to take, refuse, or may do either with.
    @Test(arguments: [
        "[[]   ]", "[\"\"]", "[]", "[\"a\"]", "[false]", "[null, 1, \"1\", {}]", "[null]", "[1\n]", " [1]", "[1,null,null,null,2]", "[2] ", "[0e+1]", "[0e1]", "[ 4]",
        "[-0.000000000000000000000000000000000000000000000000000000000000000000000000000001]\n", "[20e1]", "[-0]", "[-123]", "[-1]", "[1E22]", "[1E-2]", "[1E+2]", "[123e45]", "[123.456e78]", "[1e-2]",
        #"{"asd":"sdf", "dfg":"fgh"}"#, #"{"a":"b","a":"c"}"#, #"{"":0}"#, #"{"foo\u0000bar": 42}"#, #"{ "min": -1.0e+28, "max": 1.0e+28 }"#, #"{"title":"\u041f\u043e"}"#, "{\n\"a\": \"b\"\n}",
        #"["\u0060\u012a\u12AB"]"#, #"["\uD801\udc37"]"#, #"["\"\\\/\b\f\n\r\t"]"#, #"["\\u0000"]"#, #"["\uDBFF\uDFFF"]"#, "[\"\u{2028}\"]", "[\"\u{FFFF}\"]", #"["\uFFFF"]"#, "\" \"", "42", "-0.1", "null",
        "\"\"", "true", "[\"a\"]\n", " [] ", "[\u{7F}]",
        // Not JSON.
        "[1 true]", "[a\u{E9}]", "[\"\": 1]", "[\"\"],", "[,1]", "[1,,2]", "[\"x\"]]", "[\"\",]", "[\"x\"", "[x", "[3[4]]", "[1:2]", "[,]", "[-]", "[   , \"\"]", "[\"a\",\n4\n,1,", "[1,]", "[\"\u{B}a\"\\f]", "[*]",
        "[fals]", "[++1234]", "[+1]", "[+Inf]", "[-01]", "[-1.0.]", "[-2.]", "[-NaN]", "[.-1]", "[.2e-3]", "[0.1.2]", "[0.3e+]", "[0.3e]", "[0.e1]", "[0E+]", "[0E]", "[1.0e+]", "[1.0e-]", "[1.0e]", "[1 000.0]",
        "[1eE2]", "[2.e+3]", "[2.e-3]", "[9.e+]", "[Inf]", "[NaN]", "[\u{FF11}]", "[1+2]", "[0x1]", "[-foo]", "[- 1]", "[-012]", "[-.123]", "[-1x]", "[1ea]", "[1.8011670033376514H-308]", "[1.2a-3]", "[012]",
        #"["x", truth]"#, #"{[: "x"}"#, #"{"x", null}"#, #"{"x"::"b"}"#, #"{"a":"a" 123}"#, "{key: 'value'}", #"{"id":0,}"#, #"{'a':0}"#, #"{"id":0,,,,,}"#, #"{"a":"b"}/**/"#, #"{"a":"b"}#"#, #"{"a" b}"#, #"{:"b"}"#,
        #"{"a" "b"}"#, #"{"a":"#, #"{"a""#, "{1:1}", "{null:null,null:null}", #"{"a":"b",,"c":"d"}"#, #"["\uD800\"]"#, #"["\uD800\u1"]"#, #"["\uD800\u1x"]"#, "[é]", #"["\a"]"#, #"["\x00"]"#, #"["\\\"]"#, "[\"\\\t\"]",
        "[\"\\\u{1F300}\"]", #"["\"]"#, #"["\u00A"]"#, #"["\uD834\uDd"]"#, #"["\uqqqq"]"#, #"[\n]"#, "[\\u0020\"asd\"]", "\"", "['single quote']", "abc", #"["\"#, "[\"new\nline\"]", #""\UA66D""#, #"""x"#, "<.>", "[<null>]",
        "[1]x", "[1]]", "\u{FEFF}", "[][]", "]", #"{"":"#, #"{"a": true} "x""#, "[\"asd]", "a\u{E5}", "[True]", "1]", #"{"x": true,"#, "", "\u{FEFF}{}", "[\"a", "{\"a\":\"a", #"{"a":/*comment*/"b"}"#, "2@", "{}}", "{\"\":", "*", "[1,",
        "[,", "[[", "{", "{,", "{[", "{\"a", "{'a'", #"["\{["\{["\{["\{"#, "\u{E9}", "[\u{C}]", "\u{2060}", "[\"\u{0}\"]", "[\u{A0}]",
        // Either.
        "[123.456e-789]", "[0.4e00669999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999969999999006]", "[-1e+9999]", "[1.5e+9999]", "[-123123e100000]",
        "[123123e100000]", "[-123123123123123123123123123123]", "[100000000000000000000]", #"["\uDADA"]"#, #"["\uD888\u1234"]"#, #"["\uD800\n"]"#, #"["\uDd1ea"]"#, #"["\uD800\uD800\n"]"#, #"["\ud800abc"]"#,
    ])
    func `JSONTestSuite's texts`(_ text: String) { #expect(Differential.problem(text) == nil) }

    @Test func `bytes that aren't UTF-8, in any place`() {
        for bytes in [[0xFF], [0x80], [0xC3], [0xE2, 0x82], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xC0, 0xAF], [0xF0, 0x9F, 0x98]] as [[UInt8]] {
            for start in 0..<70 {
                let filler = Array(repeating: UInt8(ascii: "x"), count: start)
                for text in [Array("[\"".utf8) + filler + bytes + Array(#"","a\n"]"#.utf8), Array("[\"".utf8) + filler + Array("\\n".utf8) + bytes + Array("\\t\"]".utf8), filler.map { _ in 0x20 } + bytes] {
                    #expect(Differential.problem(text) == nil)
                    #expect(Differential.problem(text, invalidText: .repaired) == nil)
                }
            }
        }
    }

    @Test func `both limits, together with other errors`() throws {
        let texts = ["[[1,2],[3,[4]],{\"a\":[5]}]", "[[1,2],[3,[4]],{\"a\":[5]}", "[1,2,3,]", "[1,2,\"\\x\",3]", "[1,2,\"\u{1}\",3]", "7", "[]", "{}", "[1,2]]"]
        for text in texts {
            for depth in 0..<5 {
                for count in 0..<12 {
                    #expect(Differential.problem(Array(text.utf8), maximumDepth: depth, maximumValueCount: count) == nil)
                }
            }
        }
        func read(_ text: String, _ count: Int) throws -> JSONValue { try JSONValue(parsing: Array(text.utf8).span.bytes, maximumValueCount: count) }
        #expect(try read(#"{"a":[1,2],"b":null}"#, 5) == ["a": [1, 2], "b": .null])
        #expect(throws: BytesError.limitExceeded) { _ = try read(#"{"a":[1,2],"b":null}"#, 4) }
        #expect(throws: BytesError.limitExceeded) { _ = try read("1", 0) }
    }

    @Test func `deep nesting`() {
        for (open, close) in [("[", "]"), (#"{"a":"#, "}")] {
            // (Not deeper: a debug build takes 3 KB of a thread's 512 for each level.)
            for depth in [1, 63, 64, 65, 128, 129] {
                let text = String(repeating: open, count: depth) + "1" + String(repeating: close, count: depth)
                for limit in [depth - 1, depth, depth + 1] {
                    #expect(Differential.problem(Array(text.utf8), maximumDepth: limit) == nil)
                }
                #expect(Differential.problem(Array(text.utf8.dropLast()), maximumDepth: depth) == nil)
            }
        }
    }
}

// MARK: - Numbers

@Suite struct JSONNumberTests {
    static let hard = [
        // Halfway between two doubles, and next to it.
        "9007199254740993", "9007199254740993.0", "9007199254740992.9999", "9007199254740993.0000000000000001", "9007199254740995.0", "1.00000000000000011102230246251565",
        "1.00000000000000011102230246251565404236316680908203125", "1.00000000000000011102230246251565404236316680908203124", "1.00000000000000011102230246251565404236316680908203126", "9.5367431640625e-07",
        "4503599627370496.5", "4503599627370497.5", "1125899906842624.125", "1125899906842624.375", "18014398509481985.0", "18014398509481987e0", "36028797018963971.0", "0.500000000000000166533453693773481063544750213623046875",
        // The ends of what a double holds.
        "5e-324", "2.4703282292062327e-324", "2.4703282292062328e-324", "4.9406564584124654e-324", "2.2250738585072011e-308", "2.2250738585072012e-308", "2.2250738585072014e-308", "1.7976931348623157e308",
        "1.7976931348623158e308", "1.7976931348623159e308", "1e308", "1e309", "1e400", "-1e400", "1e-400", "-1e-400", "0e400", "0.0e-400", "0e999999999999999999999999", "1e999999999999999999999999", "1e-999999999999999999999999",
        // Where the paths change.
        "1e22", "1e23", "1e27", "1e28", "1e-22", "1e-23", "1e-27", "1e-28", "9007199254740991e22", "9007199254740992e22", "9007199254740993e22", "9007199254740991e-22", "9007199254740993e-22", "9999999999999999999e27",
        "9999999999999999999e-27", "9999999999999999999.0", "99999999999999999999.0", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "-9223372036854775809", "18446744073709551615", "18446744073709551616",
        "9999999999999999999", "10000000000000000000", "0.1", "0.2", "0.3", "0.30000000000000004", "123456789012345678", "0.1234567890123456789", "0.12345678901234567", "0.00000000000000000001", "0.000000000000000001", "-0", "-0.0", "-0e5",
        "1234567.12345678", "12345678.1", "12345678", "123456789", "1234567890123456", "12345678901234567", "7.2057594037927933e16", "8.5e-5", "6.62607015e-34", "6.02214076e23", "3.1415926535897932384626433832795028841971",
    ]

    /// The number as the standard library reads it, by itself, as an element, and before the text's end.
    private static func problem(_ text: String) -> String? {
        let isInteger = !text.contains { ".eE".contains($0) }
        let expected: JSONValue = isInteger ? Int64(text).map { .integer($0) } ?? .double(Double(text)!) : .double(Double(text)!)
        for (before, after) in [("", ""), ("[", ",1]"), ("[1, ", " ]")] {
            guard let value = try? JSONValue(indexing: Array((before + text + after).utf8).span.bytes, maximumDepth: 2, maximumValueCount: 9, invalidText: .rejected) else { return "\(text): refused" }
            let number = value.array.map { before.count == 1 ? $0[0] : $0[1] } ?? value
            guard Differential.areEqual(number, expected) else { return "\(text): \(number), not \(expected)" }
        }
        return Differential.problem(text)
    }

    @Test(arguments: hard) func `hard numbers`(_ text: String) { #expect(Self.problem(text) == nil) }

    @Test func `random numbers are the nearest doubles`() { #expect(Self.problems(count: 3000, seed: 1).prefix(3).isEmpty) }

    static func problems(count: Int, seed: UInt64) -> [String] {
        var random = SplitMix64(seed: seed), problems: [String] = []
        for _ in 0..<count {
            // 1 to 19 digits with a point anywhere and an exponent to ±30; a double's own digits; and halfway between two doubles, as an integer.
            let digits = random.next() >> (random.next() % 64), exponent = Int(random.next() % 61) - 30
            let places = Int(random.next() % 20), power = String(repeating: "0", count: max(0, places - String(digits).count + 1)) + String(digits)
            let double = Double(bitPattern: random.next()), odd = (random.next() | 1 << 63) >> 10 | 1
            var texts = ["\(digits)", "\(digits)e\(exponent)", "\(places == 0 ? power : power.dropLast(places) + "." + power.suffix(places))", "\(odd)", "\(odd).0", "\(odd)e\(exponent)"]
            if double.isFinite { texts.append("\(double)") }
            problems += texts.compactMap(problem)
        }
        return problems
    }
}

// MARK: - Bulk

@Suite(.bulk) struct JSONBulkTests {
    @Test(arguments: 0..<16) func `random documents`(_ seed: UInt64) { #expect(JSONDifferentialTests.problems(documents: 4000, mutations: 12, seed: 100 + seed).prefix(3).isEmpty) }

    @Test(arguments: JSONDifferentialTests.samples) func `every byte changed to every other`(_ sample: String) {
        for start in [0, 30, 63] {
            #expect(JSONDifferentialTests.changed(String(repeating: " ", count: start) + sample, to: Array(0...255)).prefix(3).isEmpty)
        }
    }

    @Test(arguments: 0..<8) func `random numbers`(_ seed: UInt64) { #expect(JSONNumberTests.problems(count: 200_000, seed: 100 + seed).prefix(3).isEmpty) }
}
