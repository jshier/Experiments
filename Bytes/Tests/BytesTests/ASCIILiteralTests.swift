import Bytes
import Testing

/// ASCII literals as bytes: `Byte` and `ByteN` literals, `write("…")`, and `expect("…")`.
@Suite struct ASCIILiteralTests {
    /// Every length through 40: each tail group after whole 16-byte groups, and a one-character literal, whose
    /// `StaticString` has no pointer representation.
    static let texts: [StaticString] = [
        "a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg", "abcdefgh", "abcdefghi", "abcdefghij", "abcdefghijk",
        "abcdefghijkl", "abcdefghijklm", "abcdefghijklmn", "abcdefghijklmno", "abcdefghijklmnop",
        "abcdefghijklmnopq", "abcdefghijklmnopqr", "abcdefghijklmnopqrs", "abcdefghijklmnopqrst",
        "abcdefghijklmnopqrstu", "abcdefghijklmnopqrstuv", "abcdefghijklmnopqrstuvw", "abcdefghijklmnopqrstuvwx",
        "abcdefghijklmnopqrstuvwxy", "abcdefghijklmnopqrstuvwxyz", "abcdefghijklmnopqrstuvwxyz0",
        "abcdefghijklmnopqrstuvwxyz01", "abcdefghijklmnopqrstuvwxyz012", "abcdefghijklmnopqrstuvwxyz0123",
        "abcdefghijklmnopqrstuvwxyz01234", "abcdefghijklmnopqrstuvwxyz012345", "abcdefghijklmnopqrstuvwxyz0123456",
        "abcdefghijklmnopqrstuvwxyz01234567", "abcdefghijklmnopqrstuvwxyz012345678",
        "abcdefghijklmnopqrstuvwxyz0123456789", "abcdefghijklmnopqrstuvwxyz0123456789A",
        "abcdefghijklmnopqrstuvwxyz0123456789AB", "abcdefghijklmnopqrstuvwxyz0123456789ABC",
        "abcdefghijklmnopqrstuvwxyz0123456789ABCD",
    ]

    @Test func literalsPickTheirTypes() throws {
        let bytes = try [UInt8](byteCapacity: 28) { (writer) throws(BytesError) in
            try writer.write("/") // A `Byte`.
            try writer.write("\r\n")
            try writer.write("HTTP/1.1")
            try writer.write("Content-Length: ") // 16: one group.
            try writer.write(Byte(ascii: "!"))
        }
        #expect(bytes == Array("/\r\nHTTP/1.1Content-Length: !".utf8))

        var reader = AlignedBytesReader(bytes.span)
        try reader.expect("/")
        try reader.expect("\r\n")
        try reader.expect("HTTP/1.1")
        try reader.expect("Content-Length: ")
        let last = try reader.read(Byte.self)
        #expect(last == "!")
        switch last {
        case "?": Issue.record("matched the wrong byte")
        case "!": break
        default: Issue.record("matched no byte")
        }
    }

    @Test func writesEveryLength() throws {
        for text in Self.texts {
            let expected = Array(text.description.utf8)
            let written = try [UInt8](byteCapacity: expected.count) { (writer) throws(BytesError) in
                try writer.write(text)
            }
            #expect(written == expected, "\(text)")

            // One byte short: throws, and writes nothing.
            var storage = [UInt8](repeating: 0, count: expected.count &- 1)
            var output = storage.mutableSpan
            var writer = AlignedBytesWriter(&output)
            #expect(throws: BytesError.insufficientCapacity) { try writer.write(text) }
            let shortOffset = writer.byteOffset
            _ = consume writer
            #expect(shortOffset == 0)
            #expect(storage.allSatisfy { $0 == 0 }, "\(text)")

            // Mid-byte: the text is the next bits.
            let packed = try [UInt8](byteCapacity: expected.count &+ 1) { (writer) throws(BytesError) in
                try writer.write(0b101 as Bits<3>)
                try writer.write(text)
                try writer.write(0 as Bits<5>)
            }
            var bits = BytesReader(packed.span)
            #expect(try bits.read(Bits<3>.self) == 0b101)
            for byte in expected {
                #expect(try bits.read(UInt8.self) == byte)
            }
        }
    }

    @Test func expectsEveryLength() throws {
        for text in Self.texts {
            let expected = Array(text.description.utf8)
            var reader = AlignedBytesReader(expected.span)
            try reader.expect(text)
            let atEnd = reader.isAtEnd
            #expect(atEnd)

            // The first or the last byte differs (the last group, past whole 16-byte groups): throws, and
            // consumes nothing.
            for index in [0, expected.count &- 1] {
                var changed = expected
                changed[index] = UInt8(ascii: "?")
                var mismatched = AlignedBytesReader(changed.span)
                // Not `#expect(throws:)`: its closure mutates a copy of the reader, so the position below
                // wouldn't show what `expect` consumed.
                do throws(BytesError) {
                    try mismatched.expect(text)
                    Issue.record("\(text) matched changed bytes")
                } catch {
                    #expect(error == .mismatch)
                }
                let consumed = mismatched.byteOffset
                #expect(consumed == 0, "\(text) at \(index)")
            }

            var short = AlignedBytesReader(expected.span.extracting(droppingLast: 1))
            #expect(throws: BytesError.insufficientData) { try short.expect(text) }

            // Mid-byte: the text is the next bits, and a mismatch leaves the bit position.
            let packed = try [UInt8](byteCapacity: expected.count &+ 1) { (writer) throws(BytesError) in
                try writer.write(0b101 as Bits<3>)
                try writer.write(text)
                try writer.write(0 as Bits<5>)
            }
            var bits = BytesReader(packed.span)
            _ = try bits.read(Bits<3>.self)
            try bits.expect(text)
            #expect(try bits.read(Bits<5>.self) == 0)
            var wrong = packed
            wrong[wrong.count &- 1] ^= 0b1000_0000 // A bit of the text's last byte (its first 3 bits are there).
            var mismatchedBits = BytesReader(wrong.span)
            _ = try mismatchedBits.read(Bits<3>.self)
            do throws(BytesError) {
                try mismatchedBits.expect(text)
                Issue.record("\(text) matched changed bits")
            } catch {
                #expect(error == .mismatch)
            }
            let position = (mismatchedBits.byteOffset, mismatchedBits.bitOffset)
            #expect(position == (0, 3), "\(text)")
        }
    }

    @Test func emptyTextIsNothing() throws {
        let bytes: [UInt8] = [1]
        var reader = AlignedBytesReader(bytes.span)
        try reader.expect("")
        #expect(try reader.read(UInt8.self) == 1)
        let written = try [UInt8](byteCapacity: 1) { (writer) throws(BytesError) in
            try writer.write("")
            try writer.write(UInt8(2))
        }
        #expect(written == [2])
    }
}
