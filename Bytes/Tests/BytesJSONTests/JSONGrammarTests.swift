import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// RFC 8259's grammar by recursive descent, too simple to be wrong, and nothing of BytesJSON's: whether a text is JSON, and how deep it goes.
private struct Grammar {
    private let text: [UInt8]
    private var index = 0
    private(set) var depth = 0
    private(set) var isValid = false

    /// Whether the text is an array or an object: what the index takes.
    var isContainer: Bool { text.first { !Self.isBlank($0) }.map { $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: "{") } ?? false }

    init(_ text: [UInt8]) {
        self.text = text
        let isValue = value(0)
        blanks()
        isValid = isValue && index == text.count && String(validating: text, as: UTF8.self) != nil
    }

    private static func isBlank(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }

    private mutating func blanks() {
        while index < text.count, Self.isBlank(text[index]) { index += 1 }
    }

    private mutating func has(_ bytes: String) -> Bool {
        guard index < text.count, bytes.utf8.contains(text[index]) else { return false }
        index += 1
        return true
    }

    private mutating func digits() -> Bool {
        let start = index
        while has("0123456789") {}
        return index > start
    }

    private mutating func unit() -> Int? {
        guard index + 4 <= text.count, text[index..<(index + 4)].allSatisfy({ $0 < 0x80 && Character(Unicode.Scalar($0)).isHexDigit }) else { return nil }
        defer { index += 4 }
        return Int(String(decoding: text[index..<(index + 4)], as: UTF8.self), radix: 16)
    }

    private mutating func string() -> Bool {
        guard has("\"") else { return false }
        while index < text.count {
            let byte = text[index]
            index += 1
            if byte == UInt8(ascii: "\"") { return true }
            if byte < 0x20 { return false }
            guard byte == UInt8(ascii: "\\"), !has("\"\\/bfnrt") else { continue }
            guard has("u"), let high = unit() else { return false }
            guard (0xD800..<0xE000).contains(high) else { continue }
            guard high < 0xDC00, has("\\"), has("u"), let low = unit(), (0xDC00..<0xE000).contains(low) else { return false }
        }
        return false
    }

    private mutating func contents(_ end: String, _ level: Int, hasNames: Bool) -> Bool {
        depth = max(depth, level + 1)
        // (Too deep for every reader, whatever follows, and for this one's stack.)
        if depth > 1000 { return false }
        blanks()
        if has(end) { return true }
        while true {
            if hasNames {
                blanks()
                guard string() else { return false }
                blanks()
                guard has(":") else { return false }
            }
            guard value(level + 1) else { return false }
            blanks()
            if has(end) { return true }
            guard has(",") else { return false }
        }
    }

    private mutating func value(_ level: Int) -> Bool {
        blanks()
        for word in ["true", "false", "null"] where text[index...].starts(with: word.utf8) {
            index += word.utf8.count
            return true
        }
        if index < text.count, text[index] == UInt8(ascii: "\"") { return string() }
        if has("[") { return contents("]", level, hasNames: false) }
        if has("{") { return contents("}", level, hasNames: true) }
        _ = has("-")
        guard has("0") || digits() else { return false }
        if has(".") { guard digits() else { return false } }
        if has("eE") {
            _ = has("+-")
            return digits()
        }
        return true
    }
}

/// Every reader against the grammar above, and their values against each other's.
private struct Comparison: ~Copyable {
    private(set) var problems: [String] = []

    /// Reads used again and again, as they would be.
    private var reader = JSONReader(maximumDepth: JSONReader.greatestDepth)

    mutating func check(_ text: [UInt8]) {
        let grammar = Grammar(text), bytes = text.span.bytes
        var isRead = false, isSame = true
        let indexed = JSONValue(visiting: bytes, maximumDepth: 1000, maximumValueCount: .max, invalidText: .rejected)
        // (Values deeper than that take more of a thread's stack than there is.)
        if grammar.depth <= 200 {
            let scanned = try? JSONValue(scanning: bytes, maximumDepth: 1000, maximumValueCount: .max, invalidText: .rejected)
            isSame = scanned.map { scanned in indexed.map { Differential.areEqual($0, scanned) } ?? !grammar.isContainer } ?? (indexed == nil)
            // (Not `try?`: an optional view escapes, to the compiler.)
            do {
                let value = try reader.read(bytes).value
                isRead = true
                isSame = isSame && scanned.map { Differential.areEqual(value, $0) } ?? false
            } catch {}
        } else {
            isRead = (try? reader.read(bytes)) != nil
        }
        let isValid = (try? JSONReader.validate(bytes, maximumDepth: 1000)) != nil, isRight = grammar.isValid && grammar.depth <= 1000
        guard isValid != isRight || isRead != isRight || (indexed != nil) != (isRight && grammar.isContainer) || !isSame, problems.count < 10 else { return }
        problems.append("\(String(decoding: text, as: UTF8.self).debugDescription): \(isRight ? "JSON" : "not JSON"), validated \(isValid), read \(isRead), \(isSame ? "" : "not ")the same")
    }

    /// The text after some blanks: elsewhere in its blocks of 64 bytes.
    mutating func check(_ text: some Collection<UInt8>, after count: Int) { check(Array(repeating: 0x20, count: count) + text) }
}

/// What a text can be made of wrongly and rightly, in pieces.
private struct Pieces {
    var random: SplitMix64

    static let blanks = ["", "", "", " ", "\n", "\t", "\r\n  ", String(repeating: " ", count: 61), String(repeating: "\n", count: 64), String(repeating: " ", count: 130)]
    static let strings = [
        #""""#, #""a""#, #""\\""#, #""\"""#, #""\\\"""#, #""\u00e9""#, #""\uD83D\uDE00""#, #""\ud83d\ude00\uD83D\uDE00""#, #""\u0041\uDBFF\uDFFF\n""#, #""{[,:]}""#, #""true1 -""#, #""é漢""#, #""/\/\b\f\n\r\t""#,
        "\"" + String(repeating: "x", count: 70) + "\"", "\"" + String(repeating: "\\\\", count: 35) + "\"", #""\\u12""#, "\"fifteen of them\"", "\"sixteen of them.\"", "\"sixteen of them.\"", "\"seventeen of them\"",
    ]
    static let scalars = [
        "0", "-0", "1", "12", "-1.5", "0.0", "1e5", "1E+10", "0e-0", "123456789012345678901234567890.0123456789012345678901234567890e+123", String(repeating: "7", count: 70), "true", "false", "null",
        "-122.42082200000003", "0.12345678901234567", "1234567890123456", "12345678901234567",
    ]
    static let wrong = [
        "{", "}", "[", "]", ",", ":", "\"", "\\", "-", "+", ".", "e", "0", "01", "1.", "1.e1", ".5", "1e", "1e+", "--1", "1.5.5", "1e5e5", "tru", "truee", "true1", "nulll", "nul", "falsetrue", "True", #""\x""#, #""\u12g4""#,
        #""\uD83D""#, #""\uDE00""#, #""\uD83Dx\uDE00""#, #""\uD83D\n\uDE00""#, #""\uD83D\\uDE00""#, #""\uD83D\uD83D\uDE00""#, #""\uD83D\uDE0""#, #""\u""#, #""\"#, "\u{1}", "\"\n\"", "/", "\u{0}", "\u{B}", "\u{C}",
        "\u{1A}", "\u{A0}", "'a'", "{}", "[]", "\"a\"", "1", "true", ",,", "::", "\"a\":1", "\"a\":",
    ]

    private mutating func any(_ pieces: [String]) -> String { pieces[Int(random.next() % UInt64(pieces.count))] }

    private mutating func value(_ depth: Int, budget: inout Int, into pieces: inout [String]) {
        budget -= 1
        pieces.append(any(Self.blanks))
        let kind = random.next() % 6
        if depth == 0 || kind < 3 && depth < 6 && budget > 0 {
            let isObject = random.next() % 2 == 0
            pieces.append(isObject ? "{" : "[")
            for index in 0..<random.next() % 5 {
                if index > 0 { pieces.append(",") }
                if isObject { pieces += [any(Self.blanks), any(Self.strings), any(Self.blanks), ":"] }
                value(depth + 1, budget: &budget, into: &pieces)
            }
            pieces += [any(Self.blanks), isObject ? "}" : "]"]
        } else {
            pieces.append(any(kind == 5 ? Self.strings : Self.scalars))
        }
        pieces.append(any(Self.blanks))
    }

    /// A text, right or with up to two pieces and a byte wrong, or cut.
    mutating func text() -> [UInt8] {
        var pieces: [String] = [], budget = 12
        value(0, budget: &budget, into: &pieces)
        if random.next() % 3 == 0 { pieces.removeAll { $0.allSatisfy(\.isWhitespace) } }
        for _ in 0..<random.next() % 3 {
            let index = Int(random.next() % UInt64(pieces.count))
            switch random.next() % 5 {
            case 0 where pieces.count > 1: pieces.remove(at: index)
            case 1: pieces.insert(any(Self.wrong), at: index)
            case 2: pieces[index] = any(Self.wrong)
            case 3: pieces.swapAt(index, Int(random.next() % UInt64(pieces.count)))
            default: pieces.append(any(Self.wrong))
            }
        }
        var text = Array(pieces.joined().utf8)
        if random.next() % 4 == 0, !text.isEmpty {
            let index = Int(random.next() % UInt64(text.count)), others = Array("\"\\{}[],:0123456789-+.eEu dDcC8 \n\u{1}tfn/".utf8)
            switch random.next() % 3 {
            case 0: text.remove(at: index)
            case 1: text[index] = others[Int(random.next() % UInt64(others.count))]
            default: text[index] ^= 1 << UInt8(random.next() % 8)
            }
        }
        return random.next() % 6 == 0 ? Array(text.prefix(Int(random.next() % UInt64(text.count + 1)))) : text
    }
}

/// Which texts are JSON, against a grammar written for these tests. (Which error a text gives, and what its values are: `JSONDifferentialTests`.)
@Suite struct JSONGrammarTests {
    static func problems(randomTexts count: Int, seed: UInt64) -> [String] {
        var comparison = Comparison(), pieces = Pieces(random: SplitMix64(seed: seed))
        for _ in 0..<count {
            let text = pieces.text()
            comparison.check(text, after: Int(pieces.random.next() % 64))
        }
        return comparison.problems
    }

    /// Every sequence of `length` tokens whose first is the one at `first`: as it is, in an array, and in an object, across a block's edge.
    static func problems(sequencesOf length: Int, first: Int) -> [String] {
        let tokens = ["{", "}", "[", "]", ",", ":", "\"a\"", "1", "true", " "].map { Array($0.utf8) }
        var comparison = Comparison(), random = SplitMix64(seed: UInt64(first))
        for number in 0..<(1..<length).reduce(1, { count, _ in count * tokens.count }) {
            var left = number, text = tokens[first]
            for _ in 1..<length {
                text += tokens[left % tokens.count]
                left /= tokens.count
            }
            let start = max(0, 64 - Int(random.next() % UInt64(text.count + 2)))
            comparison.check(text)
            comparison.check("[".utf8 + text + "]".utf8, after: start)
            comparison.check("{".utf8 + text + "}".utf8, after: start)
        }
        return comparison.problems
    }

    /// Alphabets of which every short string is an element: numbers, escapes, surrogates (both halves), words.
    static let alphabets = [("019-+.eE ", "[", "]"), (#"\u"dD8cC0n/"#, "[\"", "\"]"), (#"\u"dDC8f0"#, #"["\ud83"#, "\"]"), (#"\ud8cE0"#, #"["\uD83D"#, "0\"]"), ("truefalsn ", "[", "]")]

    static func problems(stringsOf length: Int, alphabet index: Int) -> [String] {
        let (alphabet, before, after) = alphabets[index], letters = Array(alphabet.utf8)
        var comparison = Comparison(), random = SplitMix64(seed: UInt64(index))
        for number in 0..<(0..<length).reduce(1, { count, _ in count * letters.count }) {
            var left = number, text = Array(before.utf8)
            for _ in 0..<length {
                text.append(letters[left % letters.count])
                left /= letters.count
            }
            text += after.utf8
            comparison.check(text, after: 64 - Int(random.next() % UInt64(text.count + 1)))
        }
        return comparison.problems
    }

    @Test(arguments: 0..<4 as Range<UInt64>) func `random texts, right and nearly right`(_ seed: UInt64) { #expect(Self.problems(randomTexts: 1500, seed: seed).isEmpty) }

    @Test(arguments: 0..<10) func `every sequence of tokens`(_ first: Int) { #expect(Self.problems(sequencesOf: 3, first: first).isEmpty) }

    @Test(arguments: alphabets.indices) func `every short string of an alphabet`(_ index: Int) { #expect(Self.problems(stringsOf: 3, alphabet: index).isEmpty) }

    /// An array's nodes point to it from every level: words of 63 levels are put aside and taken up again.
    @Test(arguments: [1, 2, 61, 62, 63, 64, 65, 125, 126, 127, 128, 190]) func `levels of nesting`(_ depth: Int) {
        var comparison = Comparison()
        let open = String(repeating: "[", count: depth), close = String(repeating: "]", count: depth)
        for start in [0, 1, 31, 60, 63] {
            for text in [
                open + close, open + close + "]", open + close + "[]", open + "[" + close, String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth),
                String(repeating: "[1,", count: depth) + "2" + String(repeating: ",3]", count: depth), String(repeating: "[{\"b\":", count: depth / 2) + "[]" + String(repeating: "}]", count: depth / 2),
                String(repeating: "[{\"b\":", count: depth / 2) + "[]" + String(repeating: "]}", count: depth / 2),
            ] { comparison.check(text.utf8, after: start) }
        }
        #expect(comparison.problems.isEmpty)
    }

    @Test(arguments: [999, 1000, 1001]) func `the deepest there is`(_ depth: Int) throws {
        let text = Array((String(repeating: "[", count: depth) + String(repeating: "]", count: depth)).utf8)
        var reader = JSONReader(maximumDepth: 1000)
        if depth <= 1000 {
            try JSONReader.validate(text.span.bytes, maximumDepth: 1000)
            _ = try reader.read(text.span.bytes)
        } else {
            #expect(throws: BytesError.limitExceeded) { try JSONReader.validate(text.span.bytes, maximumDepth: 1000) }
            #expect(throws: BytesError.limitExceeded) { _ = try reader.read(text.span.bytes) }
        }
    }

    /// A text deeper than any stack is checked all the same; a value of one isn't made, whatever is asked for.
    @Test func `deeper than a stack`() throws {
        let text = Array((String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)).utf8)
        try JSONReader.validate(text.span.bytes, maximumDepth: .max)
        #expect(throws: BytesError.insufficientData) { try JSONReader.validate(text.span.bytes.extracting(..<150_000), maximumDepth: .max) }
        #expect { try JSONValue(json: text, maximumDepth: .max) } throws: { ($0 as? JSONReadingError)?.reason == .text(.limitExceeded) && ($0 as? JSONReadingError)?.offset == 1000 }
    }

    /// Escapes far apart and close together, before and after the 64 bytes that are looked at at once, in a text that goes on and one that ends.
    @Test func `escapes at every place`() throws {
        var reader = JSONReader()
        for (escape, character) in [("\\n", "\n"), ("\\\\", "\\"), ("\\u00e9", "é"), ("\\ud83d\\ude00", "😀")] {
            for first in 0..<140 {
                for second in [0, 1, 15, 16, 17, 49, 63, 64, 65, 130, 200] {
                    for last in [0, 5, 40, 100] {
                        let parts = [first, second, last].map { String(repeating: "x", count: $0) }
                        let string = parts.joined(separator: character), escaped = parts.joined(separator: escape)
                        for end in ["\"]", "\"" + String(repeating: " ", count: 90) + "]"] {
                            let text = Array("[\"\(escaped)\(end)".utf8)
                            guard try JSONValue(json: text.span.bytes) == [.string(string)], try reader.read(text.span.bytes).value == [.string(string)] else {
                                Issue.record("\(escape) at \(first) and \(second) after it")
                                return
                            }
                        }
                    }
                }
            }
        }
    }

    /// Strings of every length around what a `String` holds in itself, at the text's end and before more of it.
    @Test func `strings of every length`() throws {
        for character in ["x", "é", "漢", "😀"] {
            for count in 0..<40 {
                let string = String(repeating: "y", count: count % 3) + String(repeating: character, count: count)
                for (before, after) in [("[", "]"), ("[", ",1,2,3,4,5,6,7,8,9]"), ("[ \"\\n\", ", "]"), (String(repeating: " ", count: 60) + "[", "]")] {
                    let text = Array("\(before)\"\(string)\"\(after)".utf8), values = try #require(JSONValue(json: text.span.bytes).array)
                    let read = values[before.contains("n") ? 1 : 0].string
                    #expect(read == string)
                    // Its own representation, too: a string that's equal but isn't the library's own would show here.
                    #expect(read?.utf8.count == string.utf8.count && read?.hashValue == string.hashValue && read.map { $0 + "z" } == string + "z")
                }
            }
        }
    }

    /// Long names that come again, and ones that only look alike by their length and ends.
    @Test func `names that repeat`() throws {
        let names = (0..<600).map { "the_first_part_\(String(repeating: "\($0 % 7)", count: $0 % 40))_and_the_last" }
        let text = Array(("[" + names.map { "{\"\($0)\":1,\"another_name_that_is_long\":2}" }.joined(separator: ",") + "]").utf8)
        let values = try #require(JSONValue(json: text.span.bytes).array)
        #expect(values.compactMap { $0.object?.members.first?.name } == names)
        #expect(values.allSatisfy { $0["another_name_that_is_long"] == 2 })
    }
}

@Suite(.bulk) struct JSONGrammarBulkTests {
    @Test(arguments: 100..<116 as Range<UInt64>) func `random texts, right and nearly right`(_ seed: UInt64) { #expect(JSONGrammarTests.problems(randomTexts: 400_000, seed: seed).isEmpty) }

    @Test(arguments: 0..<10) func `every sequence of tokens`(_ first: Int) { #expect(JSONGrammarTests.problems(sequencesOf: 6, first: first).isEmpty) }

    @Test(arguments: JSONGrammarTests.alphabets.indices) func `every short string of an alphabet`(_ index: Int) { #expect(JSONGrammarTests.problems(stringsOf: 6, alphabet: index).isEmpty) }

    /// JSONTestSuite's, JSON_checker's, and simdjson's own texts, each at every place in a block, and cut everywhere.
    @Test(arguments: 0..<8) func `the checkers' texts`(_ part: Int) throws {
        let directory = try TestData.file(set: "json-corpus", name: "jsonchecker")
        let files = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension.hasSuffix("json") }
        #expect(files.count > 1000)
        var comparison = Comparison()
        for (index, file) in files.sorted(by: { $0.path < $1.path }).enumerated() where index % 8 == part {
            let text = try Array(Data(contentsOf: file))
            for start in 0..<(text.count < 100_000 ? 64 : 2) { comparison.check(text, after: start) }
            if text.count < 3000 {
                for count in 0..<text.count { comparison.check(Array(text[..<count])) }
            }
        }
        #expect(comparison.problems.isEmpty)
    }

    /// Numbers as programs write them, of all lengths and exponents, against C's `strtod`. (Next to ties, and longer: `JSONNumberTests`.)
    @Test(arguments: 0..<16 as Range<UInt64>) func `numbers read as C reads them`(_ seed: UInt64) throws {
        var random = SplitMix64(seed: seed), problems: [String] = []
        func digits(_ count: UInt64) -> String { String((0..<count).map { _ in Character(Unicode.Scalar(UInt8(48 + random.next() % 10))) }) }
        func number() -> String {
            let sign = random.next() % 4 == 0 ? "-" : ""
            switch random.next() % 6 {
            case 0:
                let value = Double(bitPattern: random.next() >> 1)
                return value.isFinite ? "\(sign)\(value)" : "0.5"
            case 1: return "\(sign)\(Double(random.next() % 1_000_000_000_000) / 1e6)"
            case 2: return "\(sign)\(random.next() % 100_000).\(digits(1 + random.next() % 24))"
            case 3: return "\(sign)\(random.next() >> (random.next() % 64))e\(Int(random.next() % 700) - 360)"
            case 4: return "\(sign)0.\(String(repeating: "0", count: Int(random.next() % 12)))\(digits(1 + random.next() % 20))"
            default: return "\(sign)\(random.next() >> (random.next() % 64))"
            }
        }
        for _ in 0..<500 {
            let numbers = (0..<1000).map { _ in number() }, text = Array("[\(numbers.joined(separator: ","))]".utf8)
            let values = try #require(JSONValue(json: text.span.bytes).array)
            for (number, value) in zip(numbers, values) {
                let isRight = switch value {
                case let .integer(integer): Int64(number) == integer
                case let .double(double): double.bitPattern == strtod(number, nil).bitPattern && (number.contains { ".eE".contains($0) } || Int64(number) == nil)
                default: false
                }
                if !isRight { problems.append("\(number): \(value)") }
            }
        }
        #expect(problems.prefix(3).isEmpty)
    }
}
