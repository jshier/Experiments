import Bytes
import BytesBase64
import BytesTestSupport
import Foundation
import Testing

// Random inputs come from `SampleBytes.random` (SplitMix64) seeded with the test's size argument, or a fixed seed:
// a failure names its argument, so it reproduces.

/// Decodes `text` through a reader and writer into an array with room to spare.
func decoded(_ text: String, alphabet: Base64.Alphabet = .standard, padding: Bool = true) throws(LocatedBytesError) -> [UInt8] {
    let characters = Array(text.utf8)
    var output = [UInt8](repeating: 0xEE, count: Base64.maximumDecodedByteCount(of: characters.count) + 8)
    var span = output.mutableSpan
    var writer = AlignedBytesWriter(&span)
    var reader = AlignedBytesReader(characters.span)
    try Base64.decode(&reader, into: &writer, alphabet: alphabet, padding: padding)
    let written = writer.byteCount
    precondition(reader.isAtEnd)
    return Array(output.prefix(written))
}

/// The error decoding `text` throws, if any.
func decodingError(_ text: [UInt8], alphabet: Base64.Alphabet = .standard, padding: Bool = true) -> LocatedBytesError? {
    do throws(LocatedBytesError) {
        _ = try Base64.decodedBytes(text.span.bytes, alphabet: alphabet, padding: padding)
        return nil
    } catch {
        return error
    }
}

@Suite struct DecodingTests {
    @Test func rfc4648Vectors() throws {
        let vectors = [("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v"), ("foob", "Zm9vYg=="),
                       ("fooba", "Zm9vYmE="), ("foobar", "Zm9vYmFy")]
        for (output, input) in vectors {
            #expect(try decoded(input) == Array(output.utf8), "\(input)")
            #expect(try Base64.decodedBytes(input) == Array(output.utf8), "\(input)")
            #expect(try decoded(input.replacing("=", with: ""), padding: false) == Array(output.utf8), "\(input)")
        }
    }

    /// Text in lines (as PEM and XML hold it), with whitespace before, between, inside groups, and after the
    /// padding: decoded as the text without it. Anything else is still an error, and so is whitespace alone
    /// where padding is missing.
    @Test(arguments: [0, 1, 2, 3, 47, 48, 49, 64, 200, 4_097])
    func skipsWhitespace(count: Int) throws {
        let bytes = SampleBytes.random(count, seed: UInt64(count))
        let lines = Data(bytes).base64EncodedString(options: [.lineLength64Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        #expect(try Base64.decodedBytes(ignoringWhitespaceIn: lines) == bytes)
        var spread = " \t"
        for character in Base64.encodedString(bytes.span.bytes) {
            spread += "\(character) \n"
        }
        #expect(try Base64.decodedBytes(ignoringWhitespaceIn: spread) == bytes)
        #expect(try Base64.decodedBytes(ignoringWhitespaceIn: spread.utf8Span.span.bytes) == bytes)
        #expect(throws: LocatedBytesError.self) { _ = try Base64.decodedBytes(ignoringWhitespaceIn: lines + "\u{0B}") }
        #expect(throws: LocatedBytesError.self) { _ = try Base64.decodedBytes(ignoringWhitespaceIn: lines + "A") }
        if count % 3 != 0 {
            #expect(throws: LocatedBytesError.self) {
                _ = try Base64.decodedBytes(ignoringWhitespaceIn: lines.replacing("=", with: " "))
            }
        }
    }

    /// Text with whitespace decoded into a writer, across the 1,024-character buffers its characters are gathered
    /// in: 768 bytes fill one exactly, 767 end it with "=", 769 and 770 put the last group in the next. Lines of 64
    /// and of 76 (CRLF), one character at a time, whitespace around, none; padded and not.
    @Test(arguments: [0, 1, 2, 3, 47, 700, 767, 768, 769, 770, 1_536, 3_000])
    func decodesIgnoringWhitespaceIntoAWriter(count: Int) throws {
        func lines(_ text: String, _ length: Int, _ separator: String) -> String {
            stride(from: 0, to: text.count, by: length).map {
                String(text.dropFirst($0).prefix(length))
            }.joined(separator: separator)
        }
        let bytes = SampleBytes.random(count, seed: UInt64(count))
        for padding in [true, false] {
            let text = Base64.encodedString(bytes.span.bytes, padding: padding)
            let spaced = text.map { "\($0) " }.joined()
            for layout in [text, lines(text, 64, "\n"), lines(text, 76, "\r\n"), spaced, "\n\t" + text + " \n\n"] {
                let characters = Array(layout.utf8)
                var output = [UInt8](repeating: 0xEE, count: Base64.maximumDecodedByteCount(of: characters.count))
                var span = output.mutableSpan
                var writer = AlignedBytesWriter(&span)
                try Base64.decode(ignoringWhitespaceIn: characters.span.bytes, into: &writer, padding: padding)
                let written = writer.byteCount
                #expect(Array(output.prefix(written)) == bytes, "\(padding) \(layout.prefix(80).debugDescription)")
            }
        }
    }

    /// Errors skipping whitespace are at their offsets in the text, whitespace included, in any buffer.
    @Test func whitespaceErrorOffsets() {
        func error(_ text: String, padding: Bool = true) -> LocatedBytesError? {
            do throws(LocatedBytesError) {
                _ = try Base64.decodedBytes(ignoringWhitespaceIn: text, padding: padding)
                return nil
            } catch {
                return error
            }
        }
        #expect(error("Zm9v\nY*==") == LocatedBytesError(.invalidValue, byteOffset: 6))
        #expect(error(" Zm9v\r\nYh==\n") == LocatedBytesError(.invalidValue, byteOffset: 8)) // Unused bits set.
        #expect(error("Zm9v\nYg=\n") == LocatedBytesError(.insufficientData, byteOffset: 9)) // The text's end.
        #expect(error("Zm9v\nY\n", padding: false) == LocatedBytesError(.insufficientData, byteOffset: 7))
        // 1,024 characters in 16 lines of 64, then a bad one on the next line: in the second buffer.
        let line = String(repeating: "QUJD", count: 16)
        let long = Array(repeating: line, count: 16).joined(separator: "\n") + "\nQU*D\n"
        #expect(error(long) == LocatedBytesError(.invalidValue, byteOffset: 16 * 65 + 2))
        // Padding ending a full buffer, with more characters after it: misplaced.
        let early = String(repeating: "QUJD", count: 255) + "QQ==\nQUJD"
        #expect(error(early) == LocatedBytesError(.invalidValue, byteOffset: 1022))
        #expect(error(String(repeating: "QUJD", count: 255) + "QQ==\n") == nil)
    }

    /// Lines are taken to be as long as the first: whatever isn't so (a space or a line break inside one of the right length, other line breaks, a bad
    /// character, misplaced padding) decodes, or fails at the same place, as the text without its whitespace does.
    @Test(arguments: [15, 16, 17, 60, 64, 76, 255, 256, 257])
    func linesUnlikeTheFirst(lineLength: Int) throws {
        var random = SplitMix64(seed: UInt64(lineLength))
        for round in 0..<300 {
            let bytes = SampleBytes.random(Int.random(in: 1...3_000, using: &random), seed: UInt64(round))
            var characters = Array(Base64.encodedString(bytes.span.bytes).utf8)
            // A bad character in every third text, and in every sixth padding where there's more after it.
            if round % 3 == 1 { characters[Int.random(in: 0..<characters.count, using: &random)] = round % 2 == 0 ? UInt8(ascii: "*") : UInt8(ascii: "=") }
            let lineBreak = Array([" ", "\n", "\r\n", "\t \n"][round % 4].utf8)
            var text: [UInt8] = [], places: [Int] = []
            for (index, character) in characters.enumerated() {
                if index > 0, index % lineLength == 0 { text += lineBreak }
                // (A round without any, one with a few, one with many.)
                if index > lineLength, round % 5 > 0, UInt64.random(in: 0..<(round % 5 == 1 ? 1_000 : 40), using: &random) == 0 {
                    text += [[0x20], [0x0A], [0x0D, 0x0A]][index % 3]
                }
                places.append(text.count)
                text.append(character)
            }
            if round % 2 == 0 { text += lineBreak }
            let expected: Result<[UInt8], LocatedBytesError>
            do throws(LocatedBytesError) {
                expected = try .success(Base64.decodedBytes(characters.span.bytes))
            } catch {
                expected = .failure(LocatedBytesError(error.error, byteOffset: places[error.byteOffset]))
            }
            let decoded: Result<[UInt8], LocatedBytesError>
            do throws(LocatedBytesError) {
                decoded = try .success(Base64.decodedBytes(ignoringWhitespaceIn: text.span.bytes))
            } catch {
                decoded = .failure(error)
            }
            #expect(decoded == expected, "round \(round)")
        }
    }

    /// Lines into exactly as much room as they need, and a byte less: nothing is written past it.
    @Test func linesIntoExactRoom() throws {
        for lineLength in [16, 20, 28, 32, 64, 76, 100, 256] {
            for count in [1, 11, 12, 13, 48, 57, 58, 192, 228, 229, 1_000] {
                let bytes = SampleBytes.random(count, seed: UInt64(count)), characters = Array(Base64.encodedString(bytes.span.bytes).utf8)
                let text = Array(stride(from: 0, to: characters.count, by: lineLength).map { characters[$0..<min($0 + lineLength, characters.count)] }.joined(separator: "\r\n".utf8))
                for missing in 0...1 {
                    var output = [UInt8](repeating: 0xEE, count: count + 32)
                    var whole = output.mutableSpan
                    var span = whole._mutatingExtracting(first: count - missing)
                    var writer = AlignedBytesWriter(&span), failure: BytesError?
                    do throws(LocatedBytesError) { try Base64.decode(ignoringWhitespaceIn: text.span.bytes, into: &writer) } catch { failure = error.error }
                    #expect(failure == (missing == 0 ? nil : .insufficientCapacity) && writer.byteCount == (missing == 0 ? count : 0), "\(count) in lines of \(lineLength)")
                    #expect((missing != 0 || output.starts(with: bytes)) && output[(count - missing)...].allSatisfy { $0 == 0xEE }, "\(count) in lines of \(lineLength)")
                }
            }
        }
    }

    /// Out of room in the second buffer: the error is at the start, and the writer keeps nothing.
    @Test func whitespaceCapacity() throws {
        let text = Array(Array(repeating: String(repeating: "QUJD", count: 16), count: 20).joined(separator: "\n").utf8)
        var output = [UInt8](repeating: 0, count: 900) // 960 needed; the first buffer's 768 fit.
        var span = output.mutableSpan
        var writer = AlignedBytesWriter(&span)
        try writer.write(0x01 as Byte)
        #expect(throws: LocatedBytesError(.insufficientCapacity, byteOffset: 0)) {
            try Base64.decode(ignoringWhitespaceIn: text.span.bytes, into: &writer)
        }
        #expect(writer.byteCount == 1)
    }

    /// Every length through several blocks (each tail length 0 to 60 after 0, 1, and 2 blocks, and each
    /// last group), in both alphabets, padded and not: round trips, and Foundation agrees.
    @Test(arguments: Array(0...200) + [1_000, 4_095, 4_096, 65_537])
    func roundTrips(count: Int) throws {
        let bytes = SampleBytes.random(count, seed: UInt64(count))
        for alphabet in [Base64.Alphabet.standard, .urlSafe] {
            for padding in [true, false] {
                let text = Base64.encodedString(bytes.span.bytes, alphabet: alphabet, padding: padding)
                #expect(try decoded(text, alphabet: alphabet, padding: padding) == bytes)
            }
        }
        let text = Base64.encodedString(bytes.span.bytes)
        #expect(try Base64.decodedBytes(text) == bytes)
        #expect(Data(base64Encoded: text).map(Array.init) == bytes)
    }

    /// Every character in every position of a group, through the block kernel and the last group.
    @Test func everyValueInEveryPosition() throws {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var text: [UInt8] = []
        for offset in 0..<4 {
            for value in 0..<64 {
                text.append(alphabet[(value + offset) % 64])
            }
        }
        let bytes = try Base64.decodedBytes(text.span.bytes)
        #expect(bytes == Array(Data(base64Encoded: Data(text))!))
    }

    /// A character that isn't in the alphabet, at every position of texts that take each path: the error
    /// is at that character, nothing is consumed, and the writer keeps nothing.
    @Test(arguments: [8, 64, 68, 100, 128, 132, 256, 300])
    func invalidCharacters(count: Int) throws {
        let bytes = SampleBytes.random(count / 4 * 3, seed: UInt64(count))
        let text = Array(Base64.encodedString(bytes.span.bytes).utf8)
        #expect(text.count == count)
        let wrong: [UInt8] = [UInt8(ascii: "*"), 0x00, 0x7F, 0x80, 0xC3, 0xFF, UInt8(ascii: "-"), UInt8(ascii: "_"),
                              UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "@"), UInt8(ascii: "[")]
        for position in 0..<count {
            var bad = text
            bad[position] = wrong[position % wrong.count]
            // The last two characters may be padding: "=" in their places is valid there.
            let error = try #require(decodingError(bad), "position \(position)")
            #expect(error == LocatedBytesError(.invalidValue, byteOffset: position), "position \(position)")
        }
        // "=" before the last two characters.
        for position in 0..<(count - 2) {
            var bad = text
            bad[position] = UInt8(ascii: "=")
            #expect(decodingError(bad)?.error == .invalidValue, "position \(position)")
        }
    }

    /// Every byte value in every position of a group, through the block kernel (a 68-character text) and
    /// through the last block alone (8 characters), in each alphabet, including one whose table is built at
    /// run time: valid exactly for the alphabet's characters, with their values.
    @Test func everyByteInEveryPosition() throws {
        // "." and "_": a window built at run time. "." and "~": too far apart for one, so the portable path.
        let windowed = Base64.Alphabet(character62: UInt8(ascii: "."), character63: UInt8(ascii: "_"))
        let unwindowed = Base64.Alphabet(character62: UInt8(ascii: "."), character63: UInt8(ascii: "~"))
        for alphabet in [Base64.Alphabet.standard, .urlSafe, windowed, unwindowed] {
            let characters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)
                + [alphabet.character62, alphabet.character63]
            for length in [8, 68] {
                for position in 0..<4 {
                    for byte in 0...255 {
                        var text = [UInt8](repeating: UInt8(ascii: "A"), count: length)
                        text[position] = UInt8(byte)
                        let value = characters.firstIndex(of: UInt8(byte))
                        let error = decodingError(text, alphabet: alphabet)
                        guard let value else {
                            #expect(error == LocatedBytesError(.invalidValue, byteOffset: position), "\(byte) at \(position)")
                            continue
                        }
                        #expect(error == nil, "\(byte) at \(position)")
                        let bytes = try Base64.decodedBytes(text.span.bytes, alphabet: alphabet)
                        let bits = UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2])
                        #expect(bits == UInt32(value) << (18 - 6 * position), "\(byte) at \(position)")
                    }
                }
            }
        }
    }

    @Test func failuresConsumeAndKeepNothing() throws {
        let text = Array(("QUJD" + String(repeating: "QUJD", count: 40) + "QU*D").utf8)
        var output = [UInt8](repeating: 0, count: 200)
        var span = output.mutableSpan
        var writer = AlignedBytesWriter(&span)
        try writer.write(0x01_02 as Byte2)
        var reader = AlignedBytesReader(text.span)
        try reader.skip(byteCount: 4)
        #expect(throws: LocatedBytesError(.invalidValue, byteOffset: 4 + 160 + 2)) {
            try Base64.decode(&reader, into: &writer)
        }
        #expect(reader.byteOffset == 4)
        #expect(writer.byteCount == 2)
    }

    @Test func padding() throws {
        // Padding where it's expected, and only there.
        #expect(decodingError(Array("Zg=".utf8)) == LocatedBytesError(.insufficientData, byteOffset: 3))
        #expect(decodingError(Array("Zg".utf8)) == LocatedBytesError(.insufficientData, byteOffset: 2))
        #expect(decodingError(Array("Z===".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 1))
        #expect(decodingError(Array("====".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 0))
        #expect(decodingError(Array("Zg==Zg==".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 2))
        #expect(decodingError(Array("Zm=v".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 2))
        // Without padding: no "=", and no group of one character.
        #expect(try decoded("Zg", padding: false) == [0x66])
        #expect(try decoded("Zm8", padding: false) == [0x66, 0x6F])
        #expect(decodingError(Array("Zg==".utf8), padding: false) == LocatedBytesError(.invalidValue, byteOffset: 2))
        #expect(decodingError(Array("Zm9vY".utf8), padding: false) == LocatedBytesError(.insufficientData, byteOffset: 5))
    }

    @Test func unusedBitsMustBeZero() {
        // "Zg==" is canonical for 0x66; "Zh==" has a low bit set in the unused part of "h".
        #expect(decodingError(Array("Zh==".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 1))
        #expect(decodingError(Array("Zm9=".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 2))
        #expect(decodingError(Array("Zm8=".utf8)) == nil)
        #expect(decodingError(Array("Zh".utf8), padding: false) == LocatedBytesError(.invalidValue, byteOffset: 1))
    }

    @Test func capacity() throws {
        let text = Array("Zm9vYmFy".utf8)
        var output = [UInt8](repeating: 0, count: 5)
        var span = output.mutableSpan
        var writer = AlignedBytesWriter(&span)
        #expect(throws: LocatedBytesError(.insufficientCapacity, byteOffset: 0)) {
            try Base64.decode(text.span.bytes, into: &writer)
        }
        #expect(writer.byteCount == 0)
        // Padded text needs room only for the bytes it decodes to.
        var exact = [UInt8](repeating: 0, count: 4)
        var exactSpan = exact.mutableSpan
        var exactWriter = AlignedBytesWriter(&exactSpan)
        try Base64.decode(Array("Zm9vYg==".utf8).span.bytes, into: &exactWriter)
        #expect(exactWriter.byteCount == 4)
    }

    @Test func otherAlphabets() throws {
        let bytes: [UInt8] = [0xFB, 0xFF, 0xBF] // "+/+/" standard, "-_-_" URL-safe
        #expect(try decoded("-_-_", alphabet: .urlSafe) == bytes)
        #expect(try decoded("+/+/") == bytes)
        #expect(decodingError(Array("-_-_".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 0))
        #expect(decodingError(Array("+/+/".utf8), alphabet: .urlSafe) == LocatedBytesError(.invalidValue, byteOffset: 0))
        let custom = Base64.Alphabet(character62: UInt8(ascii: "."), character63: UInt8(ascii: "!"))
        let text = Base64.encodedString(bytes.span.bytes, alphabet: custom)
        #expect(text == ".!.!")
        #expect(try decoded(text, alphabet: custom) == bytes)
    }

    /// The portable path, groups then the last group, which ARM64 builds don't otherwise use: every length
    /// and padding, and its errors.
    @Test func portablePath() throws {
        func decodePortably(_ text: [UInt8], alphabet: Base64.Alphabet = .standard, padding: Bool = true) throws(LocatedBytesError) -> [UInt8] {
            try [UInt8](alignedByteCapacity: Base64.maximumDecodedByteCount(of: text.count)) { (writer) throws(LocatedBytesError) in
                try Base64._decodeGroups(text.span.bytes, padding: padding, into: &writer, alphabet: alphabet, at: 0)
            }
        }
        for count in 1...100 {
            let bytes = SampleBytes.random(count, seed: UInt64(count))
            for alphabet in [Base64.Alphabet.standard, .urlSafe] {
                for padding in [true, false] {
                    let text = Array(Base64.encodedString(bytes.span.bytes, alphabet: alphabet, padding: padding).utf8)
                    #expect(try decodePortably(text, alphabet: alphabet, padding: padding) == bytes)
                }
            }
        }
        #expect(throws: LocatedBytesError(.invalidValue, byteOffset: 5)) { _ = try decodePortably(Array("QUJDQ*JD".utf8)) }
        #expect(throws: LocatedBytesError(.invalidValue, byteOffset: 1)) { _ = try decodePortably(Array("Zh==".utf8)) }
        #expect(throws: LocatedBytesError(.invalidValue, byteOffset: 2)) { _ = try decodePortably(Array("Zm9=".utf8)) }
        // The last two "=" are padding; the first is a misplaced data character.
        #expect(throws: LocatedBytesError(.invalidValue, byteOffset: 5)) { _ = try decodePortably(Array("QUJDZ===".utf8)) }
        #expect(decodingError(Array("QUJDZ===".utf8)) == LocatedBytesError(.invalidValue, byteOffset: 5))
        #expect(throws: LocatedBytesError(.invalidValue, byteOffset: 1)) { _ = try decodePortably(Array("Zh".utf8), padding: false) }
    }

    /// The portable kernel, which ARM64 builds don't otherwise use.
    @Test func portableKernel() throws {
        var generator = SplitMix64(seed: 0xB64)
        for alphabet in [Base64.Alphabet.standard, .urlSafe] {
            let bytes = generator.bytes(3 * 100)
            let text = Array(Base64.encodedString(bytes.span.bytes, alphabet: alphabet).utf8)
            var reader = AlignedBytesReader(text.span)
            let groups = try reader.read(viewing: InlineArray<4, UInt8>.self, count: 100)
            var output = [UInt8](repeating: 0, count: 300)
            var span = output.mutableSpan
            var writer = AlignedBytesWriter(&span)
            let valid = try writer.write(InlineArray<3, UInt8>.self, count: 100, filling: { decodedGroups in
                Base64.decode(groups, into: &decodedGroups, alphabet: alphabet)
            })
            #expect(valid)
            #expect(output == bytes)

            var bad = text
            bad[123] = 0x80
            var badReader = AlignedBytesReader(bad.span)
            let badGroups = try badReader.read(viewing: InlineArray<4, UInt8>.self, count: 100)
            var badSpan = output.mutableSpan
            var badWriter = AlignedBytesWriter(&badSpan)
            let badValid = try badWriter.write(InlineArray<3, UInt8>.self, count: 100, filling: { decodedGroups in
                Base64.decode(badGroups, into: &decodedGroups, alphabet: alphabet)
            })
            #expect(!badValid)
        }
    }
}
