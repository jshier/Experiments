import Bytes
import BytesJSON
import BytesTesting
import BytesTestSupport
import Testing

/// `JSONTextWriter` against what the standard library and Bytes' own escaping write. One writer is used for everything, so what's before each text is another's rest.
struct WritingComparison: ~Copyable {
    private var writer = JSONTextWriter()
    private(set) var problems: [String] = []

    private mutating func check(_ value: some JSONWritable, is expected: [UInt8]) {
        writer.removeAll()
        writer.write(value)
        if ![UInt8](copying: writer.bytes).elementsEqual(expected), problems.count < 20 {
            problems.append("\(value) is written \(String(decoding: writer.bytes, as: UTF8.self)), not \(String(decoding: expected, as: UTF8.self))")
        }
    }

    /// The shortest digits that are read as the same number: `description`'s, but for whole numbers.
    mutating func check(_ value: Float) { check(value, is: Array((value.isFinite ? Int64(exactly: value).map(String.init) ?? value.description : "null").utf8)) }
    mutating func check(_ value: Double) { check(value, is: Array((value.isFinite ? Int64(exactly: value).map(String.init) ?? value.description : "null").utf8)) }

    mutating func check(_ value: some FixedWidthInteger & JSONWritable) { check(value, is: Array(String(value).utf8)) }

    mutating func check(_ value: String) {
        var expected: [UInt8] = [UInt8(ascii: "\"")]
        expected.append(jsonEscapingUTF8: value.utf8.span.bytes)
        check(value, is: expected + [UInt8(ascii: "\"")])
        // As a value and as a name too, which other code writes.
        check(JSONValue.object([value: .string(value)]), is: Array("{".utf8) + expected + Array("\":".utf8) + expected + Array("\"}".utf8))
    }

    /// Numbers of every size, with few digits and with many, and next to powers of two.
    mutating func check(randomNumbers count: Int, seed: UInt64) {
        var random = SplitMix64(seed: seed)
        for index in 0..<count {
            let bits = random.next(), power = Double(sign: .plus, exponent: Int(bits >> 8) % 2098 - 1074, significand: 1)
            switch index % 7 {
            case 0: check(Double(bitPattern: bits))
            case 1: check(Double(Int64(truncatingIfNeeded: bits) >> Int64(bits & 63)) / [1, 10, 100, 1e3, 1e4, 1e5, 1e6, 1e15, 1e19, 1e22][Int(random.next() % 10)])
            case 2: check(Double(bits >> 11) * 0x1p-53)
            case 3: check(power)
            case 4: check(bits & 1 == 0 ? power.nextUp : -power.nextDown)
            case 5: check(bits >> (random.next() & 63))
            default: check(Int64(bitPattern: bits) >> Int64(random.next() & 63))
            }
        }
    }

    /// Strings with every kind of character at random places.
    mutating func check(randomStrings count: Int, seed: UInt64) {
        var random = SplitMix64(seed: seed)
        for _ in 0..<count {
            var text = ""
            for _ in 0..<random.next() % 200 {
                let bits = random.next()
                text.append(bits % 16 == 0 ? Self.specials[Int(bits >> 8) % Self.specials.count] : Character(UnicodeScalar(UInt8(0x23 + (bits >> 8) % 57))))
            }
            check(text)
        }
    }

    static let specials: [Character] = ["\"", "\\", "\u{0}", "\u{1F}", "\n", "\u{8}", "\u{B}", "\u{C}", "\r", "\t", "é", "日", "😀", "\u{7F}", "/"]
}

@Suite struct JSONWritingTests {
    @Test func `chosen numbers`() {
        var comparison = WritingComparison()
        for value in [0, -0.0, 1, 0.1, 100, 1e15, 1e16, 1e17, 1e18, 9e18, 0x1p53, 0x1p63, 0x1p62, 1e19, 1e22, 1e23, 5e-324, .greatestFiniteMagnitude, .leastNormalMagnitude, 1e-4, 1e-5, 9.999e-5,
                      0.00012345678901234567, 123456789012345.67, 1234567890123456.5, 0x1p53 + 2, 1.5, 2.5e-300, .infinity, .nan] {
            for value in [value, -value, value.nextUp, value.nextDown] { comparison.check(value) }
        }
        for exponent in stride(from: -330, through: 310, by: 3) {
            for digits in [1, 9, 12, 99] { comparison.check(Double("\(digits)e\(exponent)") ?? 0) }
        }
        #expect(comparison.problems == [])
    }

    /// Where the distance to the next number changes, where a number of digits ends, and next to both.
    @Test func `powers of two and ten`() {
        var comparison = WritingComparison()
        for exponent in -1074...1023 {
            let power = Double(sign: .plus, exponent: exponent, significand: 1)
            for value in [power, power.nextUp, power.nextDown, power * 1.5, -power] { comparison.check(value) }
        }
        for exponent in -324...308 {
            guard let power = Double("1e\(exponent)") else { continue }
            for value in [power, power.nextUp, power.nextDown, power * 3, -power] { comparison.check(value) }
        }
        #expect(comparison.problems == [])
    }

    @Test func floats() {
        var comparison = WritingComparison(), random = SplitMix64(seed: 3)
        for value in [0, -0.0, 1, 0.1, 100, 16_777_216, 1e-4, 1e-5, 9.999e-5, 1e18, 9e18, 0x1p63, 1e19, .greatestFiniteMagnitude, .leastNormalMagnitude, .leastNonzeroMagnitude, .infinity, .nan] as [Float] {
            for value in [value, -value, value.nextUp, value.nextDown] { comparison.check(value) }
        }
        for exponent in -149...127 {
            let power = Float(sign: .plus, exponent: exponent, significand: 1)
            for value in [power, power.nextUp, power.nextDown, power * 1.5, -power] { comparison.check(value) }
        }
        for _ in 0..<20_000 { comparison.check(Float(bitPattern: UInt32(truncatingIfNeeded: random.next()))) }
        for _ in 0..<5000 { comparison.check(Float(Int16(truncatingIfNeeded: random.next())) / 1000) }
        #expect(comparison.problems == [])
    }

    @Test func `arrays of floats`() {
        var random = SplitMix64(seed: 4)
        for count in [0, 1, 2, 3, 100] {
            let numbers = (0..<count).map { $0 % 7 == 6 ? Float.infinity : Float.random(in: -1..<1, using: &random) }
            #expect(String(decoding: numbers.json(), as: UTF8.self) == "[" + numbers.map { String(decoding: $0.json(), as: UTF8.self) }.joined(separator: ",") + "]")
        }
    }

    @Test func integers() {
        var comparison = WritingComparison()
        for value in Int8.min...Int8.max { comparison.check(value) }
        for shift in 0..<64 {
            for difference in -2...2 as ClosedRange<Int64> {
                comparison.check((1 << Int64(shift)) &+ difference)
                comparison.check(UInt64(bitPattern: (1 << Int64(shift)) &+ difference))
            }
        }
        var ten: UInt64 = 1
        for _ in 0..<20 {
            for value in [ten, ten &- 1, ten &+ 1] {
                comparison.check(value)
                comparison.check(Int64(truncatingIfNeeded: value))
            }
            ten = ten &* 10
        }
        for value in [Int128.min, .max, 0, -1, 1 << 90] { comparison.check(value) }
        comparison.check(UInt128.max)
        #expect(comparison.problems == [])
    }

    @Test func `random numbers`() {
        var comparison = WritingComparison()
        comparison.check(randomNumbers: 30000, seed: 1)
        #expect(comparison.problems == [])
    }

    /// Each special character at each place, across 16 and 64 bytes.
    @Test func `strings of every length`() {
        var comparison = WritingComparison()
        let plain = String(repeating: "abcdefghij", count: 15)
        for count in 0...132 {
            comparison.check(String(plain.prefix(count)))
            for place in stride(from: 0, through: count, by: count < 34 ? 1 : 7) {
                for special in ["\"", "\n", "\u{1}", "é"] as [Character] {
                    var text = String(plain.prefix(count))
                    text.insert(special, at: text.index(text.startIndex, offsetBy: place))
                    comparison.check(text)
                }
            }
        }
        for byte in 0..<128 as Range<UInt8> {
            comparison.check(String(UnicodeScalar(byte)))
            comparison.check(String(repeating: String(UnicodeScalar(byte)), count: 70))
        }
        comparison.check(randomStrings: 300, seed: 2)
        #expect(comparison.problems == [])
    }

    /// Every length of what's before, so that memory runs out at each place of a value.
    @Test func `memory that grows`() throws {
        let value: JSONValue = ["a": [1, -2.5, "text", "a longer text with \"quotes\"", true, .null, [:], []], "a name of more than 15 bytes": ["b": false]], text = value.json()
        for count in 0...300 {
            var writer = JSONTextWriter(capacity: count)
            writer.write([JSONValue](repeating: 1, count: count / 2))
            let start = writer.byteCount
            writer.write(value)
            #expect([UInt8](copying: writer.bytes.extracting(start...)) == text)
        }
        #expect(try JSONValue(json: text.span.bytes) == value)
    }

    /// Arrays of doubles have a loop of their own: as the numbers one by one, whatever room is left.
    @Test func `arrays of doubles`() {
        var random = SplitMix64(seed: 41)
        for count in [0, 1, 2, 3, 40] {
            let numbers = (0..<count).map { $0 % 7 == 6 ? .infinity : $0 % 5 == 4 ? Double($0) : -Double.random(in: 1e-9..<1e9, using: &random) }
            let expected = "[" + numbers.map { String(decoding: $0.json(), as: UTF8.self) }.joined(separator: ",") + "]"
            for capacity in stride(from: 1, to: 1100, by: 3) {
                var writer = JSONTextWriter(capacity: capacity)
                writer.write([numbers, numbers])
                #expect(String(decoding: writer.bytes, as: UTF8.self) == "[\(expected),\(expected)]")
            }
        }
    }

    /// Hundreds of brackets that close one after the other, with every number of bytes left in the writer's memory: none is stored past it. (The writer that has just as much as it needs must grow.)
    @Test func `brackets that close together`() {
        for makesObjects in [false, true] {
            var value: JSONValue = makesObjects ? [:] : []
            for _ in 0..<300 { value = makesObjects ? ["a": value] : [value] }
            let text = String(repeating: makesObjects ? "{\"a\":" : "[", count: 300) + (makesObjects ? "{}" : "[]") + String(repeating: makesObjects ? "}" : "]", count: 300)
            for capacity in 256..<700 {
                var writer = JSONTextWriter(capacity: capacity)
                writer.write(value)
                let isSame = writer.bytes.bytesEqual(text.utf8.span.bytes)
                #expect(isSame)
                let isInside = writer.byteCount <= writer.capacity
                #expect(isInside)
            }
        }
    }

    @Test func `a writer's memory`() {
        var writer = JSONTextWriter()
        #expect(writer.byteCount == 0 && writer.bytes.byteCount == 0)
        writer.write("a")
        #expect([UInt8](copying: writer.bytes) == Array(#""a""#.utf8))
        writer.releaseMemory()
        #expect(writer.byteCount == 0)
        writer.releaseMemory()
        writer.write(12)
        #expect([UInt8](copying: writer.bytes) == Array("12".utf8))
    }

    @Test func `by hand`() {
        struct Empty: JSONWritable { func write(to _: inout JSONTextWriter) {} }
        var writer = JSONTextWriter()
        writer.beginObject()
        writer.write(1, as: "a")
        writer.write(nil as Int?, as: "left out")
        writer.write(["{", "["], as: "b\"")
        writer.writeName("c")
        writer.beginArray()
        writer.writeElement(nil as Int?)
        writer.writeElement(["x": 1.5])
        writer.endArray()
        writer.endObject()
        #expect(String(decoding: writer.bytes, as: UTF8.self) == #"{"a":1,"b\"":["{","["],"c":[null,{"x":1.5}]}"#)
        // Not JSON, but in its memory: values that write nothing, more than there's room for commas.
        #expect([Empty](repeating: Empty(), count: 1000).json().count == 1001)
    }

    @Test func `a number's text`() throws {
        #expect(JSONNumberText("1.50")?.text == "1.50")
        for text in ["", " 1", "1 ", "01", "1.", "+1", "NaN", "\"1\"", "[1]"] { #expect(JSONNumberText(text) == nil) }
        let numbers = try [JSONNumberText](json: Array("[123456789012345678901234567890.10, -0]".utf8))
        #expect(numbers.map(\.text) == ["123456789012345678901234567890.10", "-0"])
        #expect(String(decoding: numbers.json(), as: UTF8.self) == "[123456789012345678901234567890.10,-0]")
    }
}

@Suite(.bulk) struct JSONWritingBulkTests {
    @Test(arguments: 0..<8) func `random numbers`(_ seed: UInt64) {
        var comparison = WritingComparison()
        comparison.check(randomNumbers: 2_000_000, seed: seed + 100)
        #expect(comparison.problems == [])
    }

    @Test(arguments: 0..<4) func `random strings`(_ seed: UInt64) {
        var comparison = WritingComparison()
        comparison.check(randomStrings: 50000, seed: seed + 200)
        #expect(comparison.problems == [])
    }
}

/// Writes down what it's given.
private struct Record: JSONVisitor {
    var parts: [String] = []

    mutating func visitNull() { parts.append("null") }
    mutating func visit(_ value: Bool) { parts.append("\(value)") }
    mutating func visit(_ number: JSONNumberToken, in scanner: borrowing JSONScanner) { parts.append(scanner.integer(number).map { "\($0)" } ?? "\(scanner.double(number))") }
    mutating func visit(_ string: JSONStringToken, in scanner: borrowing JSONScanner) { parts.append("'\(scanner.string(string))' \(string.utf8Count)") }
    mutating func visitName(_ name: JSONStringToken, in scanner: borrowing JSONScanner) { parts.append("\(scanner.string(name)):") }
    mutating func beginArray() { parts.append("[") }
    mutating func endArray() { parts.append("]") }
    mutating func beginObject() { parts.append("{") }
    mutating func endObject() { parts.append("}") }
}

@Suite struct JSONVisitorTests {
    @Test func `every part`() throws {
        var record = Record()
        try record.visit(#" {"a": [1, -2.5, 1e2, 12345678901234567890, 9223372036854775808], "b\n": {}, "c": [[], true, false, null, "é\"\u00e9\ud83d\ude00"]} "#.utf8.span.bytes)
        #expect(record.parts == ["{", "a:", "[", "1", "-2.5", "100.0", "1.2345678901234567e+19", "9.223372036854776e+18", "]", "b\n:", "{", "}", "c:", "[", "[", "]", "true", "false", "null",
                                 "'é\"é😀' 9", "]", "}"])
        record.parts = []
        try record.visit(" \"a\" ".utf8.span.bytes)
        #expect(record.parts == ["'a' 1"])
    }

    /// More than 64 levels, which don't fit in one word.
    @Test func `many levels`() throws {
        for depth in [1, 63, 64, 65, 127, 128, 200, 1000] {
            var record = Record()
            let text = String(repeating: #"[{"a":"#, count: depth / 2) + String(repeating: "[", count: depth % 2) + "1" + String(repeating: "]", count: depth % 2) + String(repeating: "}]", count: depth / 2)
            try record.visit(text.utf8.span.bytes, maximumDepth: depth)
            #expect(record.parts.joined() == text.replacing("\"", with: ""))
            #expect(throws: JSONReadingError.self) { try record.visit(text.utf8.span.bytes, maximumDepth: depth - 1) }
        }
    }

    @Test func `what's wrong`() {
        for text in ["", "[", "[1,]", "{\"a\"}", "[1] 2", "tru", "[1}", "{\"a\":1]"] {
            var record = Record()
            #expect(throws: JSONReadingError.self) { try record.visit(text.utf8.span.bytes) }
        }
    }
}

@Suite struct JSONLinesTests {
    @Test func lines() throws {
        let text = "[1]\n\n  {\"a\": 2} \r\n3\n\"a\\nb\"\n[4]"
        #expect(try JSONLines.read(JSONValue.self, from: text.utf8.span.bytes) == [[1], ["a": 2], 3, "a\nb", [4]])
        #expect(try JSONLines.read(JSONValue.self, from: (text + "\n").utf8.span.bytes).count == 5)
        #expect(try JSONLines.read(JSONChecked.self, from: "\n \n".utf8.span.bytes).isEmpty)
    }

    /// Up to the first that's wrong, which its error says the place of.
    @Test func errors() throws {
        var values: [[Int]] = []
        let text = "[1]\n[2]\n\n[3, true]\n[4]", bytes = text.utf8.span.bytes
        do throws(JSONReadingError) {
            try JSONLines.forEach([Int].self, in: bytes) { values.append($0) }
            Issue.record("read")
        } catch {
            #expect(error == JSONReadingError(reason: .mismatch(expected: "number"), offset: 13, path: [.index(2), .index(1)]))
        }
        #expect(values == [[1], [2]])
        // A value on two lines isn't one, and neither are two on one.
        // A line that ends early is wrong, the last one may be cut short: as in a stream.
        for (text, reason, offset) in [("[1\n[2]\n", BytesError.invalidValue, 2), ("[1]\n[2] 3\n", .invalidValue, 8), ("[1]\n[2", .insufficientData, 6)] {
            #expect { try JSONLines.read([Int].self, from: text.utf8.span.bytes) } throws: { ($0 as? JSONReadingError)?.reason == .text(reason) && ($0 as? JSONReadingError)?.offset == offset }
        }
        for text in ["[1,\n2]", "[1] [2]"] { #expect(throws: JSONReadingError.self) { try JSONLines.read([Int].self, from: text.utf8.span.bytes) } }
        // Only its own line isn't UTF-8.
        let broken = Array("[1]\n[\"".utf8) + [0xFF] + Array("\"]\n".utf8)
        var count = 0
        #expect(throws: JSONReadingError.self) { try JSONLines.forEach(JSONChecked.self, in: broken.span.bytes) { _ in count += 1 } }
        #expect(count == 1)
    }

    @Test func `a stream's values as a type`() {
        for size in 1...20 {
            var stream = JSONStream(.lines), values: [[Int]] = [], errors = 0
            let text = Array("[1, 2]\n[3]\n[true]\n\n[4]".utf8)
            func readAll(_ stream: inout JSONStream) {
                while true {
                    do throws(JSONReadingError) {
                        guard let value = try stream.next([Int].self) else { return }
                        values.append(value)
                    } catch { errors += 1 }
                }
            }
            for start in stride(from: 0, to: text.count, by: size) {
                stream.append(text.span.bytes.extracting(start..<min(start + size, text.count)))
                readAll(&stream)
            }
            stream.finish()
            readAll(&stream)
            #expect(values == [[1, 2], [3], [4]] && errors == 1)
        }
    }
}
