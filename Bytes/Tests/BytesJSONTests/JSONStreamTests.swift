import Bytes
import BytesJSON
import BytesTestSupport
import Testing

@Suite struct JSONStreamTests {
    private struct Outcome: Equatable {
        var values: [JSONValue] = [], error: BytesError?
    }

    /// All values, up to the first error, of a text that comes in pieces of those lengths, again and again.
    private static func read(_ layout: JSONStream.Layout, _ text: [UInt8], pieces: [Int], maximumValueByteCount: Int = 64 << 20) -> Outcome {
        var stream = JSONStream(layout, maximumValueByteCount: maximumValueByteCount), outcome = Outcome(), offset = 0, piece = 0
        do throws(BytesError) {
            while offset < text.count {
                let end = min(offset + pieces[piece % pieces.count], text.count)
                stream.append(text.span.bytes.extracting(offset..<end))
                while let value = try stream.next() { outcome.values.append(value.value) }
                (offset, piece) = (end, piece + 1)
            }
            stream.finish()
            while let value = try stream.next() { outcome.values.append(value.value) }
        } catch {
            outcome.error = error
        }
        return outcome
    }

    private static func documents(_ count: Int, seed: UInt64) throws -> [(text: String, value: JSONValue)] {
        var documents = Documents(seed: seed)
        return try (0..<count).map { _ in
            // (On one line: blanks may be line feeds. By bytes, since `\r\n` is a character of its own.)
            let text = String(decoding: documents.value(4).utf8.map { $0 == 0x0A ? 0x20 : $0 }, as: UTF8.self)
            return try (text, JSONValue(parsing: Array(text.utf8).span.bytes))
        }
    }

    @Test(arguments: [[1], [7], [64], [63, 1, 65], [1000], [1 << 20]]) func `random values, in pieces`(_ pieces: [Int]) throws {
        for seed in 1...4 as ClosedRange<UInt64> {
            let documents = try Self.documents(60, seed: seed), values = documents.map(\.value)
            for (lineFeed, end) in [("\n", "\n"), ("\r\n", ""), ("\n\n \n", "\n ")] {
                #expect(Self.read(.lines, Array((documents.map(\.text).joined(separator: lineFeed) + end).utf8), pieces: pieces) == Outcome(values: values))
            }
            for (start, separator, end) in [("[", ",", "]"), (" \n[ ", " ,\n", "\t] \n")] {
                #expect(Self.read(.elements, Array((start + documents.map(\.text).joined(separator: separator) + end).utf8), pieces: pieces) == Outcome(values: values))
            }
        }
    }

    /// The elements are the array's that a whole text's reader finds, or it's an error for both: also with a byte changed.
    @Test func `the same as a whole array`() throws {
        let bytes = Array(#"[]{}",:\ 01-.eu"#.utf8)
        var random = SplitMix64(seed: 5)
        for seed in 1...40 as ClosedRange<UInt64> {
            let text = try Array(("[" + Self.documents(5, seed: 100 + seed).map(\.text).joined(separator: ",") + "]").utf8)
            for _ in 0..<40 {
                var changed = text
                changed[Int(random.next() % UInt64(text.count))] = bytes[Int(random.next() % UInt64(bytes.count))]
                let whole = try? JSONValue(parsing: changed.span.bytes), outcome = Self.read(.elements, changed, pieces: [Int(random.next() % 100) + 1])
                if let array = whole?.array { #expect(outcome == Outcome(values: array)) } else { #expect(outcome.error != nil, "\(String(decoding: changed, as: UTF8.self))") }
            }
        }
    }

    @Test(arguments: [
        ("[]", [], nil), (" [ ] ", [], nil), ("[1]", [1], nil), ("[1,]", [1], .invalidValue), ("[,1]", [], .invalidValue), ("[1", [], .insufficientData), ("[1,", [1], .insufficientData),
        ("", [], .insufficientData), (" ", [], .insufficientData), ("{}", [], .invalidValue), ("[1}", [], .insufficientData), ("[1}]", [], .invalidValue), ("[1]]", [1], .trailingData), ("[1] 2", [1], .trailingData),
        ("[1 2]", [], .invalidValue), ("[tru]", [], .invalidValue), (#"["]"]"#, ["]"], nil), (#"["\"],",{"a":[",",1]},3]"#, ["\"],", ["a": [",", 1]], 3], nil), ("[[1,2],[],[[3]]]", [[1, 2], [], [[3]]], nil),
        (#"["a]"#, [], .insufficientData),
    ] as [(String, [JSONValue], BytesError?)]) func elements(_ text: String, _ values: [JSONValue], _ error: BytesError?) {
        for pieces in [[1], [3], [1000]] { #expect(Self.read(.elements, Array(text.utf8), pieces: pieces) == Outcome(values: values, error: error)) }
    }

    @Test(arguments: [
        ("", [], nil), ("\n\n", [], nil), ("1\n2", [1, 2], nil), ("1\n[2", [1], .insufficientData), ("1\n[2\n", [1], .invalidValue), ("1 2\n", [], .invalidValue), ("\"\u{E9}\"\r\n{}", ["\u{E9}", [:]], nil),
    ] as [(String, [JSONValue], BytesError?)]) func lines(_ text: String, _ values: [JSONValue], _ error: BytesError?) {
        for pieces in [[1], [3], [1000]] { #expect(Self.read(.lines, Array(text.utf8), pieces: pieces) == Outcome(values: values, error: error)) }
    }

    @Test func `a line that isn't JSON is passed over`() throws {
        var stream = JSONStream(.lines)
        stream.append(Array("1\nnope\n3\n".utf8).span.bytes)
        #expect(try stream.next()?.integer == 1)
        #expect(throws: BytesError.invalidValue) { _ = try stream.next()?.integer }
        #expect(try stream.next()?.integer == 3)
        #expect(try stream.next() == nil)
    }

    /// Every error comes once: one that's about a value is followed by the next, any other by the end.
    @Test(arguments: [
        ("[1},2]", [2], [.invalidValue]), ("[}", [], [.insufficientData]), ("1,2]", [], [.invalidValue]), ("", [], [.insufficientData]), ("[1,,2,]", [1, 2], [.invalidValue, .invalidValue]),
        ("[[[[1]]],2]", [2], [.limitExceeded]), ("[1] 2,3", [1], [.trailingData]), ("[1,\"" + String(repeating: "x", count: 200) + "\",3]", [1], [.limitExceeded]),
        ("[1," + String(repeating: "}", count: 90) + ",2]", [1, 2], [.invalidValue]),
    ] as [(String, [JSONValue], [BytesError])]) func `reading on after an error`(_ text: String, _ values: [JSONValue], _ errors: [BytesError]) {
        for pieceLength in [1, 5, 1000] {
            var stream = JSONStream(.elements, maximumDepth: 2, maximumValueByteCount: 100), read: [JSONValue] = [], thrown: [BytesError] = []
            func readAll() {
                while thrown.count < 10 {
                    do throws(BytesError) {
                        guard let value = try stream.next() else { return }
                        read.append(value.value)
                    } catch {
                        thrown.append(error)
                    }
                }
            }
            let bytes = Array(text.utf8)
            for start in stride(from: 0, to: bytes.count, by: pieceLength) {
                stream.append(bytes.span.bytes.extracting(start..<min(start + pieceLength, bytes.count)))
                readAll()
            }
            stream.finish()
            readAll()
            #expect(read == values && thrown == errors, "\(text) in pieces of \(pieceLength)")
        }
    }

    /// Pieces that come faster than values are read, and braces that belong to nothing.
    @Test(.timeLimit(.minutes(1))) func `a long text that waits`() throws {
        var stream = JSONStream(.lines), count = 0
        stream.append(Array(String(repeating: "[1,2,3,4,5,6,7,8]\n", count: 40000).utf8).span.bytes)
        while try stream.next() != nil {
            count += 1
            if count < 40000 { stream.append(Array(" ".utf8).span.bytes) }
        }
        #expect(count == 40000)
        var braces = JSONStream(.elements)
        braces.append(Array(("[" + String(repeating: "}", count: 100_000) + ",1]").utf8).span.bytes)
        #expect(throws: BytesError.invalidValue) { _ = try braces.next()?.integer }
        #expect(try braces.next()?.integer == 1)
    }

    @Test func `a value that's too long`() {
        let long = Array(("\"" + String(repeating: "a", count: 98) + "\"").utf8)
        for pieces in [[1], [1000]] {
            #expect(Self.read(.lines, long + [0x0A], pieces: pieces, maximumValueByteCount: 100).values.count == 1)
            #expect(Self.read(.lines, long + [0x0A], pieces: pieces, maximumValueByteCount: 99).error == .limitExceeded)
            #expect(Self.read(.elements, [0x5B] + long + [0x5D], pieces: pieces, maximumValueByteCount: 100).values.count == 1)
            #expect(Self.read(.elements, [0x5B] + long + [0x5D], pieces: pieces, maximumValueByteCount: 99).error == .limitExceeded)
        }
    }
}
