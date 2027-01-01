import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// The reader that works from an index of the text (`JSONValue(visiting:…)`) against the one that goes byte by byte (`JSONValue(scanning:…)`): the same value for
/// every text that's JSON, and for any other the same error from the public reader, which asks the second when the first refuses.
enum Differential {
    typealias Outcome = Result<JSONValue, JSONReadingError>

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
        let scanned = Outcome { () throws(JSONReadingError) in
            try JSONValue(scanning: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
        let indexed = JSONValue(visiting: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        let read = Outcome { () throws(JSONReadingError) in
            try JSONValue(json: text.span.bytes, maximumDepth: maximumDepth, maximumValueCount: maximumValueCount, invalidText: invalidText)
        }
        // (Numbers, strings, and words by themselves are left to the other.)
        let isRight: Bool = switch (scanned, indexed) {
        case let (.success(scanned), indexed?): areEqual(scanned, indexed)
        case let (.success(scanned), nil): scanned.array == nil && scanned.object == nil
        case (.failure, nil): true
        case (.failure, _?): false
        }
        // Without values, and with those that are asked for: the same texts, the same errors.
        var isChecked = true
        if case .rejected = invalidText, maximumValueCount == .max {
            let reason: JSONReadingError.Reason? = if case let .failure(error) = scanned { error.reason } else { nil }
            var reader = JSONReader(maximumDepth: maximumDepth), checked: JSONReadingError.Reason?, viewed: JSONReadingError.Reason?
            do throws(BytesError) { try JSONReader.validate(text.span.bytes, maximumDepth: maximumDepth) } catch { checked = .text(error) }
            do throws(BytesError) {
                let value = try reader.read(text.span.bytes).value
                if case let .success(scanned) = scanned { isChecked = areEqual(value, scanned) }
            } catch { viewed = .text(error) }
            isChecked = isChecked && checked == reason && viewed == reason
        }
        guard !isRight || !areEqual(scanned, read) || !isChecked else { return nil }
        return isRight && !isChecked ? "\(String(decoding: text, as: UTF8.self).debugDescription): checked or viewed otherwise than it's read, \(scanned)" :
            "\(String(decoding: text, as: UTF8.self).debugDescription): scanned \(scanned), indexed \(String(describing: indexed)), read \(read)"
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
            if (try? JSONValue(json: text.span.bytes)) == nil { problems.append("refused: \(String(decoding: text, as: UTF8.self))") }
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
            #expect { _ = try JSONValue(json: Array(text[..<count])) } throws: { ($0 as? JSONReadingError)?.reason == .text(.insufficientData) && ($0 as? JSONReadingError)?.offset == count }
        }
        #expect(Differential.problem(text) == nil)
    }

    /// Whether something can come after `text` that makes it JSON: what's open is closed after one of the endings that a value can be cut short in front of.
    private static func canGoOn(_ text: [UInt8]) -> Bool {
        var closing: [UInt8] = [], isInString = false, isEscaped = false
        for byte in text {
            if isInString {
                if isEscaped { isEscaped = false } else if byte == UInt8(ascii: "\\") { isEscaped = true } else if byte == UInt8(ascii: "\"") { isInString = false }
            } else {
                switch byte {
                case UInt8(ascii: "\""): isInString = true
                case UInt8(ascii: "{"): closing.append(UInt8(ascii: "}"))
                case UInt8(ascii: "["): closing.append(UInt8(ascii: "]"))
                case UInt8(ascii: "}"), UInt8(ascii: "]"): _ = closing.popLast()
                default: break
                }
            }
        }
        let end = closing.reversed() as [UInt8]
        if isInString {
            // The rest of a character, of an escape, or of a pair of them.
            let characters: [[UInt8]] = [[], [0x80], [0x80, 0x80], [0x80, 0x80, 0x80], [0xA0, 0x80], [0x90, 0x80, 0x80]]
            let escapes = ["", "n", "0", "00", "000", "0000", "u0000", "800", "8000"], lows = ["", "\\udc00", "udc00", "dc00", "c00", "00", "0"]
            let rests = characters + escapes.flatMap { escape in lows.map { Array((escape + $0).utf8) } }
            return rests.contains { rest in ["\"", "\":0"].contains { isJSON(text + rest + Array($0.utf8) + end) } }
        }
        let words = ["", "0", "\"\"", "\"\":0", ":0", "rue", "ue", "e", "alse", "lse", "se", "ull", "ll", "l"]
        return words.contains { isJSON(text + Array($0.utf8) + end) }
    }

    private static func isJSON(_ text: [UInt8]) -> Bool { JSONValue(visiting: text.span.bytes, maximumDepth: 128, maximumValueCount: .max, invalidText: .rejected) != nil || isScalar(text) }

    private static func isScalar(_ text: [UInt8]) -> Bool {
        JSONValue(visiting: ([UInt8(ascii: "[")] + text + [UInt8(ascii: "]")]).span.bytes, maximumDepth: 1, maximumValueCount: 2, invalidText: .rejected) != nil
    }

    /// An error's place is the first byte that nothing in front of can go on with: everything before it can still become JSON, and with it nothing can.
    static func misplacedErrors(documents count: Int, mutations: Int, seed: UInt64) -> [String] {
        var documents = Documents(seed: seed), problems: [String] = []
        for _ in 0..<count {
            let whole = Array(documents.value(2).utf8)
            for _ in 0..<mutations {
                var text = whole
                let index = Int(documents.random.next() % UInt64(text.count))
                text[index] = documents.random.next() % 4 != 0 ? Array("\"\\{}[]:,0 \n-.eu".utf8)[Int(documents.random.next() % 15)] : UInt8(truncatingIfNeeded: documents.random.next())
                do throws(JSONReadingError) { _ = try JSONValue(json: text) } catch {
                    let offset = error.offset, isCut = error.reason == .text(.insufficientData)
                    // (A character that isn't UTF-8 is wrong at its first byte, which could have begun another.)
                    let isCharacter = offset < text.count && text[offset] >= 0x80
                    let isRight = canGoOn(Array(text[..<offset])) && (isCut ? offset == text.count : offset < text.count && (isCharacter || !canGoOn(Array(text[...offset]))))
                    if !isRight { problems.append("\(String(decoding: text, as: UTF8.self).debugDescription): \(error)") }
                }
            }
        }
        return problems
    }

    @Test func `errors are where nothing can go on`() { #expect(Self.misplacedErrors(documents: 60, mutations: 6, seed: 7).prefix(5).isEmpty) }

    /// Where a text is wrong, by the byte.
    @Test(arguments: [
        ("[1, nope]", 5), ("[1,]", 3), ("[01]", 2), (#"{"a" 1}"#, 5), (#"{"a":1,}"#, 7), ("{1:2}", 1), ("[1 2]", 3), ("[1}", 2), ("[-a]", 2), ("[1.]", 3), ("[1e+]", 4), ("tru", 3), ("trie", 2), ("", 0),
        ("  x", 2), ("1 2", 2), (#"["a\q"]"#, 4), (#"["\u12G4"]"#, 6), (#"["\udc00"]"#, 5), (#"["\ud800x"]"#, 8), (#"["\ud800\n"]"#, 9), (#"["\ud800\u0041"]"#, 10), (#"["\ud800\ue000"]"#, 10), ("[\"a\u{1}\"]", 3), ("\u{FEFF}[]", 0),
    ]) func `places of errors`(_ text: String, _ offset: Int) {
        #expect { _ = try JSONValue(json: Array(text.utf8)) } throws: { ($0 as? JSONReadingError)?.offset == offset }
        #expect(Differential.problem(text) == nil)
    }

    /// The way to what's wrong is the same whatever a text is read as.
    @Test(arguments: [
        (#"[1,{"a":[true,{"b":tru}]}]"#, "[1].a[1].b"), (#"[1,{"a":[true,{"b" 1}]}]"#, "[1].a[1]"), (#"{"a":[1,2"#, "a"), (#"{"a":[1,"#, "a[1]"), ("[[1],[2]", ""), ("[1]]", ""), (#"[{"a":[[[1]]]}]"#, "[0].a[0][0]"),
    ]) func `paths of errors`(_ text: String, _ path: String) {
        #expect { _ = try JSONValue(json: Array(text.utf8), maximumDepth: 4) } throws: { ($0 as? JSONReadingError)?.path.jsonPathText == path }
        #expect { _ = try [JSONValue](json: Array(text.utf8), maximumDepth: 4) } throws: { error in
            let error = error as? JSONReadingError
            return error?.path.jsonPathText == path || text.utf8.first == UInt8(ascii: "{") && error?.path == []
        }
    }

    /// Bytes that aren't UTF-8, in front of something else that's wrong and after it.
    @Test(arguments: [
        ([0x22, 0x61, 0xFF, 0x22], 2, BytesError.invalidValue), ([0x22, 0xC3, 0x22], 1, .invalidValue), ([0x22, 0xC3], 2, .insufficientData), ([0x22, 0xFF], 1, .invalidValue),
        ([0x22, 0xFF, 0x01, 0x22], 1, .invalidValue), ([0x22, 0x01, 0xFF, 0x22], 1, .invalidValue), ([0x5B, 0xFF, 0x5D], 1, .invalidValue), ([0x22, 0xE2, 0x82, 0x5C, 0x71], 1, .invalidValue),
        ([0x5B, 0x5D, 0xFF], 2, .trailingData),
    ] as [([UInt8], Int, BytesError)]) func `places of bytes that aren't UTF-8`(_ text: [UInt8], _ offset: Int, _ reason: BytesError) {
        #expect { _ = try JSONValue(json: text) } throws: { ($0 as? JSONReadingError)?.reason == .text(reason) && ($0 as? JSONReadingError)?.offset == offset }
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

    /// A text of several chunks of the index, whose characters are only checked from the first chunk on that isn't ASCII: one that isn't, whole or damaged, at every place.
    @Test func `characters in long texts`() throws {
        let plain = Array(("[" + Array(repeating: "\"" + String(repeating: "x", count: 30) + "\"", count: 80).joined(separator: ",") + "]").utf8)
        var reader = JSONReader()
        for place in stride(from: 2, to: plain.count - 1, by: 3) where plain[place] == UInt8(ascii: "x") && plain[place - 1] == UInt8(ascii: "x") {
            for character in [[0xC3, 0xA9], [0xF0, 0x9F, 0x98, 0x80], [0xC3], [0xA9], [0xED, 0xA0, 0x80], [0xFF]] as [[UInt8]] {
                let text = Array(plain[..<place]) + character + plain[place...], isRight = String(validating: text, as: UTF8.self) != nil
                do throws(BytesError) {
                    let view = try reader.read(text.span.bytes)
                    #expect(isRight && view.value.json() == text, "\(character) at \(place)")
                } catch {
                    #expect(!isRight && error == .invalidValue, "\(character) at \(place)")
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
        func read(_ text: String, _ count: Int) throws -> JSONValue { try JSONValue(json: Array(text.utf8).span.bytes, maximumValueCount: count) }
        #expect(try read(#"{"a":[1,2],"b":null}"#, 5) == ["a": [1, 2], "b": .null])
        #expect(throws: JSONReadingError(reason: .text(.limitExceeded), offset: 15, path: [.name("b")])) { _ = try read(#"{"a":[1,2],"b":null}"#, 4) }
        #expect(throws: JSONReadingError(reason: .text(.limitExceeded), offset: 0)) { _ = try read("1", 0) }
        // What's no value isn't one too many.
        #expect(throws: JSONReadingError(reason: .text(.invalidValue), offset: 3, path: [.index(1)])) { _ = try read("[1,]", 2) }
        #expect(throws: JSONReadingError(reason: .text(.invalidValue), offset: 0)) { _ = try read("x", 0) }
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

/// A number above 0 in decimal: 0.`digits` × 10^`exponent`, the first digit and the last not 0; none for 0.
private struct Decimal: Comparable {
    var digits: [UInt8], exponent: Int

    init(digits: some Sequence<UInt8>, exponent: Int) {
        var kept = Array(digits)
        let zeros = kept.prefix { $0 == UInt8(ascii: "0") }.count
        kept.removeFirst(zeros)
        while kept.last == UInt8(ascii: "0") { kept.removeLast() }
        (self.digits, self.exponent) = (kept, kept.isEmpty ? .min : exponent - zeros)
    }

    /// What a JSON number's text says, without its sign.
    init(_ text: String) {
        var bytes = Array(text.utf8), exponent = 0
        if bytes.first == UInt8(ascii: "-") { bytes.removeFirst() }
        if let mark = bytes.firstIndex(where: { $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }) {
            // (`Int` refuses what's too long: then it's out of every range, but not of `Int`'s once the digits are added.)
            let power = String(decoding: bytes[(mark + 1)...], as: UTF8.self)
            exponent = Int(power) ?? (power.hasPrefix("-") ? -1 << 60 : 1 << 60)
            bytes.removeSubrange(mark...)
        }
        let point = bytes.firstIndex(of: UInt8(ascii: ".")) ?? bytes.count
        self.init(digits: bytes.filter { $0 != UInt8(ascii: ".") }, exponent: point + exponent)
    }

    /// `number` × 2^`power`, exactly.
    init(_ number: UInt64, timesTwoToThe power: Int) {
        // number × 2^-n is number × 5^n × 10^-n. Least significant first, nine digits each.
        var parts = [number % 1_000_000_000, number / 1_000_000_000 % 1_000_000_000, number / 1_000_000_000_000_000_000]
        let (base, step) = power < 0 ? (5 as UInt64, 13) : (2, 30)
        var left = power.magnitude
        while left > 0 {
            let factor = (0..<min(Int(left), step)).reduce(1 as UInt64) { product, _ in product * base }
            var carry: UInt64 = 0
            for index in parts.indices {
                let product = parts[index] * factor + carry
                (parts[index], carry) = (product % 1_000_000_000, product / 1_000_000_000)
            }
            while carry > 0 {
                parts.append(carry % 1_000_000_000)
                carry /= 1_000_000_000
            }
            left -= UInt(min(Int(left), step))
        }
        var digits: [UInt8] = []
        for part in parts.reversed() {
            var scale: UInt64 = 100_000_000
            while scale > 0 {
                digits.append(UInt8(ascii: "0") + UInt8(part / scale % 10))
                scale /= 10
            }
        }
        self.init(digits: digits, exponent: digits.count + min(power, 0))
    }

    /// Halfway between the `Double` of these bits, not negative, and the next, or what would be the next after the last one.
    init(halfAbove bits: UInt64) {
        let field = Int(bits >> 52), significand = bits & (1 << 52 - 1) | (field == 0 ? 0 : 1 << 52)
        self.init(2 * significand + 1, timesTwoToThe: max(field, 1) - 1076)
    }

    static func <(first: Decimal, second: Decimal) -> Bool {
        first.exponent == second.exponent ? first.digits.lexicographicallyPrecedes(second.digits) : first.exponent < second.exponent
    }

    /// Whether `number` is the nearest `Double` to this, the even one if two are.
    func isNearest(to number: Double) -> Bool {
        let bits = number.magnitude.bitPattern, isEven = bits % 2 == 0
        if number.isFinite {
            let above = Decimal(halfAbove: bits)
            guard self < above || isEven && self == above else { return false }
        }
        guard bits > 0 else { return true }
        let below = Decimal(halfAbove: bits - 1)
        return below < self || isEven && self == below
    }
}

@Suite struct JSONNumberTests {
    static let hard = [
        // Halfway between two doubles, and next to it.
        "9007199254740993", "9007199254740993.0", "9007199254740992.9999", "9007199254740993.0000000000000001", "9007199254740995.0", "1.00000000000000011102230246251565",
        "1.00000000000000011102230246251565404236316680908203125", "1.00000000000000011102230246251565404236316680908203124", "1.00000000000000011102230246251565404236316680908203126", "9.5367431640625e-07",
        "4503599627370496.5", "4503599627370497.5", "1125899906842624.125", "1125899906842624.375", "18014398509481985.0", "18014398509481987e0", "36028797018963971.0", "0.500000000000000166533453693773481063544750213623046875",
        // The ends of what a double holds.
        "5e-324", "2.4703282292062327e-324", "2.4703282292062328e-324", "4.9406564584124654e-324", "2.2250738585072011e-308", "2.2250738585072012e-308", "2.2250738585072014e-308", "4.4501477170144025199e-308", "-0.44501477170144025199e-307", "1.7976931348623157e308",
        "1.7976931348623158e308", "1.7976931348623159e308", "1e308", "1e309", "1e400", "-1e400", "1e-400", "-1e-400", "0e400", "0.0e-400", "0e999999999999999999999999", "1e999999999999999999999999", "1e-999999999999999999999999",
        // Where the paths change.
        "1e22", "1e23", "1e27", "1e28", "1e-22", "1e-23", "1e-27", "1e-28", "9007199254740991e22", "9007199254740992e22", "9007199254740993e22", "9007199254740991e-22", "9007199254740993e-22", "9999999999999999999e27",
        "9999999999999999999e-27", "9999999999999999999.0", "99999999999999999999.0", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "-9223372036854775809", "18446744073709551615", "18446744073709551616",
        "9999999999999999999", "10000000000000000000", "0.1", "0.2", "0.3", "0.30000000000000004", "123456789012345678", "0.1234567890123456789", "0.12345678901234567", "0.00000000000000000001", "0.000000000000000001", "-0", "-0.0", "-0e5",
        "1234567.12345678", "12345678.1", "12345678", "123456789", "1234567890123456", "12345678901234567", "7.2057594037927933e16", "8.5e-5", "6.62607015e-34", "6.02214076e23", "3.1415926535897932384626433832795028841971",
    ]

    /// What's wrong with how the number is read by itself, as an element, and before the text's end. The nearest double is found by comparing every digit with what's
    /// halfway to its neighbours, not by the standard library, nor by C: both stop the process at some numbers. (Up to 17 digits, the standard library has to agree; it refuses
    /// texts of more than about 16,000 bytes.)
    private static func problem(_ text: String) -> String? {
        let isInteger = !text.utf8.contains { ".eE".utf8.contains($0) }, integer = isInteger ? Int64(text) : nil, decimal = Decimal(text)
        // (The last away from both ends, where most numbers are and wide loads fit.)
        for (before, after) in [("", ""), ("[", ",1]"), ("[1, ", " ]"), ("[1,                 ", "         ]")] {
            guard let value = try? JSONValue(json: Array((before + text + after).utf8).span.bytes, maximumDepth: 2, maximumValueCount: 9) else { return "\(text): refused" }
            let number = value.array.map { before.count == 1 ? $0[0] : $0[1] } ?? value
            let isRight: Bool = switch number {
            case let .integer(number): number == integer
            // (The same for all three.)
            case let .double(number) where before.isEmpty:
                integer == nil && (number.sign == .minus) == text.hasPrefix("-") && decimal.isNearest(to: number) && (decimal.digits.count > 17 || text.utf8.count > 100 || number == Double(text))
            case .double: integer == nil && Differential.problem(before + text + after) == nil
            default: false
            }
            guard isRight else { return "\(text.prefix(60))… (\(text.utf8.count)): \(number)" }
        }
        return Differential.problem(text)
    }

    @Test(arguments: hard) func `hard numbers`(_ text: String) { #expect(Self.problem(text) == nil) }

    /// Digits, a point, and an exponent at every place: what a reader of many digits at once has to notice in any of them.
    @Test func `a point and an exponent at every place`() {
        let digits = "9182736455463728190123", prefix = "[1,                 "
        var problems: [String] = []
        for count in 1...22 {
            for point in 1...count {
                for exponent in point...count {
                    for sign in ["", "-"] {
                        let all = Array(digits.prefix(count)), whole = String(all[..<point]), fraction = String(all[point..<exponent]), power = String(all[exponent...].prefix(3))
                        for whole in [whole, point == 1 ? "0" : whole] {
                            let number = sign + whole + (fraction.isEmpty ? "" : "." + fraction) + (power.isEmpty ? "" : "e" + all[exponent...]), text = Array("\(prefix)\(number)         ]".utf8)
                            guard case let .double(value)? = JSONValue(visiting: text.span.bytes, maximumDepth: 2, maximumValueCount: 9, invalidText: .rejected)?.array?[1] else {
                                if !fraction.isEmpty || !power.isEmpty { problems.append("\(number): not a double") }
                                continue
                            }
                            if value.bitPattern != strtod(number, nil).bitPattern { problems.append("\(number): \(value)") }
                        }
                    }
                }
            }
        }
        #expect(problems.prefix(3).isEmpty)
    }

    @Test func `random numbers are the nearest doubles`() { #expect(Self.problems(count: 3000, seed: 1).prefix(3).isEmpty) }

    private static func zeros(_ count: Int) -> String { String(repeating: "0", count: count) }

    /// Numbers of any length, both sides of how many digits are looked at one by one (770).
    @Test(arguments: [18, 19, 20, 21, 505, 506, 507, 508, 509, 510, 511, 512, 513, 768, 769, 770, 771, 772, 16382, 16383, 16384, 16385, 16386, 40000])
    func `no number is too long`(_ count: Int) {
        let zeros = Self.zeros(count), sevens = String(repeating: "7", count: count), nines = String(repeating: "9", count: count)
        let texts = [
            sevens, "-\(sevens)", nines, "1\(zeros)", "0.\(sevens)", "0.\(nines)", "-0.1\(zeros)", "0.1\(zeros)1", "7.\(sevens)e3", "1e\(zeros)1", "1e-\(zeros)22", "1E+\(zeros)308", "1e\(zeros)", "0.\(zeros)", "-0.\(zeros)", "0.\(zeros)e9", "0e\(sevens)",
            // The exponent takes the zeros back.
            "0.\(zeros)1e\(count + 1)", "0.\(zeros)1234567890123456789e\(count)", "1\(zeros)e-\(count)", "123\(zeros).5e-\(count)", "\(sevens)e-\(count)", "\(sevens).\(sevens)e-\(count)", "0.\(zeros)\(sevens)e\(count)",
            // Out of range by the exponent, whatever the digits, and by the digits.
            "\(sevens)e999999999999999999999999", "0.\(sevens)e-999999999999999999999999", "0.\(zeros)1", "\(sevens)e400",
        ]
        #expect(texts.compactMap(Self.problem).prefix(3).isEmpty)
    }

    /// Leading zeros of a fraction, which take no part in its digits.
    @Test func `zeros before the digits`() {
        var random = SplitMix64(seed: 3), problems: [String] = []
        for count in 0...30 {
            for digits in 1...21 {
                let text = String(String((0..<4).map { _ in String(random.next() | 1 << 63) }.joined().prefix(digits)))
                for exponent in ["", "e\(count)", "e-3", "e+25"] {
                    problems += ["0.\(Self.zeros(count))\(text)\(exponent)", "-0.\(Self.zeros(count))\(text)\(exponent)"].compactMap(Self.problem)
                }
            }
        }
        #expect(problems.prefix(3).isEmpty)
    }

    /// Exactly halfway between two doubles, with zeros after it, a digit above that, and one below, for some doubles of a binade: 52 of them for the subnormal ones, by their
    /// first bit, and 2,046 more. The two doubles are what it was made from.
    static func problems(halvesOfBinade binade: Int) throws -> [String] {
        var random = SplitMix64(seed: UInt64(binade)), problems: [String] = []
        let first: UInt64 = binade < 52 ? 1 << UInt64(binade): UInt64(binade - 51) << 52, count : UInt64 = binade < 52 ? first : 1 << 52
        // (The first one's half below, where doubles become half as dense, is the last one's of the binade before.)
        for bits in [first, first + random.next() % count, first + count - 1] {
            let half = Decimal(halfAbove: bits), even = bits % 2 == 0 ? bits : bits + 1
            // (A digit more has to be less than from here to either double: not so for one of a few digits, 521059184118740000 without its zeros.)
            let least = max(0, 20 - half.digits.count)
            for zeros in [least, 200, 900] {
                let exact = half.digits + Array(repeating: UInt8(ascii: "0"), count: zeros), power = half.exponent - exact.count
                // One less in a digit more: the last that isn't 0 is one less, and nines after it.
                var below = half.digits + Array(repeating: UInt8(ascii: "9"), count: zeros + 1)
                below[half.digits.count - 1] -= 1
                for (digits, power, expected) in [(exact, power, even), (exact + [UInt8(ascii: "1")], power - 1, bits + 1), (below, power - 1, bits)] {
                    let text = digits + Array("e\(power)".utf8), element = Array("[         ".utf8) + text + Array("]".utf8)
                    for value in try [JSONValue(json: element.span.bytes).array?.first, JSONValue(scanning: text.span.bytes, maximumDepth: 1, maximumValueCount: 1, invalidText: .rejected)] {
                        if case let .double(number)? = value, number.bitPattern == expected { continue }
                        problems.append("\(String(describing: value)), not \(Double(bitPattern: expected)): \(String(decoding: text, as: UTF8.self))")
                    }
                }
            }
        }
        return problems
    }

    /// The first and last binades, and some between them. (All of them: the bulk suite.)
    @Test(arguments: [0, 1, 2, 50, 51, 52, 53, 54, 1000, 1070, 1073, 1074, 1075, 1100, 1137, 1138, 2095, 2096, 2097] + Array(stride(from: 60, to: 2090, by: 97)))
    func `halves, and next to them, however far behind`(_ binade: Int) throws { #expect(try Self.problems(halvesOfBinade: binade).first == nil) }

    /// `Double(_:)` stops the process at the first of these (Swift 6.4.4).
    @Test func `numbers the standard library stops at, and like them`() {
        var problems: [String] = []
        for first in ["9516908214257811074", "9516908214257811073", "9516908214257811075"] {
            for zeros in [0, 1, 100, 380, 403, 404, 405, 748, 749, 750, 751, 752, 1000] {
                for last in ["", "1", "9"] {
                    problems += [-138 - 1, -138, -138 + 1, -zeros, -zeros - 300].compactMap { Self.problem("\(first)\(Self.zeros(zeros))\(last)e\($0)") }
                }
            }
        }
        #expect(problems.prefix(3).isEmpty)
    }

    /// 17 to 19 digits, where a guess from fewer bits would do for most, at every exponent.
    @Test func `every exponent`() {
        var random = SplitMix64(seed: 5), problems: [String] = []
        for exponent in -345...312 {
            let digits = String(random.next() | 1 << 63)
            problems += ["\(digits.prefix(17))e\(exponent)", "\(digits.prefix(19))e\(exponent)", "\(digits)7e\(exponent)", "1e\(exponent)", "-9.999999999999999999e\(exponent)"].compactMap(Self.problem)
        }
        #expect(problems.prefix(3).isEmpty)
    }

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

    @Test(arguments: 0..<16) func `errors are where nothing can go on`(_ seed: UInt64) { #expect(JSONDifferentialTests.misplacedErrors(documents: 1500, mutations: 12, seed: 100 + seed).prefix(3).isEmpty) }

    @Test(arguments: JSONDifferentialTests.samples) func `every byte changed to every other`(_ sample: String) {
        for start in [0, 30, 63] {
            #expect(JSONDifferentialTests.changed(String(repeating: " ", count: start) + sample, to: Array(0...255)).prefix(3).isEmpty)
        }
    }

    @Test(arguments: 0..<16) func `halves of every binade`(_ part: Int) throws {
        for binade in stride(from: part, to: 52 + 2046, by: 16) {
            let problems = try JSONNumberTests.problems(halvesOfBinade: binade)
            #expect(problems.isEmpty, "binade \(binade): \(problems.first ?? "")")
        }
    }

    @Test(arguments: 0..<8) func `random numbers`(_ seed: UInt64) { #expect(JSONNumberTests.problems(count: 200_000, seed: 100 + seed).prefix(3).isEmpty) }
}
