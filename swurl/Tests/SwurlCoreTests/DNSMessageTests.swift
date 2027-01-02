import SwurlCore
import Testing

/// DNS's messages, as far as `--doh-url` needs them. (`SecureParityTests` asks a server.)
struct DNSMessageTests {
    @Test func questions() {
        let question: [UInt8] = [0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0x61, 4, 0x74, 0x65, 0x73, 0x74, 0, 0, 28, 0, 1]
        #expect(DNSMessage.query(Array("a.test".utf8), .aaaa) == question)
        #expect(DNSMessage.query(Array("a.test.".utf8), .aaaa) == question)
        #expect(DNSMessage.query(Array(repeating: 0x61, count: 63), .a) != nil)
        for name in ["", ".", "a..b", String(repeating: "a", count: 64), String(repeating: "a.", count: 128)] {
            #expect(DNSMessage.query(Array(name.utf8), .a) == nil, "\(name)")
        }
        #expect(DNSMessage.query(Array(String(repeating: "a.", count: 127).utf8), .a) != nil)
    }

    /// An alias, two addresses, one of IPv6, with names written out and as pointers.
    private static let answer: [UInt8] = [
        0, 0, 0x81, 0x80, 0, 1, 0, 4, 0, 0, 0, 0,
        1, 0x61, 4, 0x74, 0x65, 0x73, 0x74, 0, 0, 1, 0, 1,
        0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 4, 1, 0x62, 0xC0, 14,
        1, 0x62, 0xC0, 14, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1,
        0xC0, 36, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 2,
        0xC0, 36, 0, 28, 0, 1, 0, 0, 0, 60, 0, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
    ]

    @Test func answers() {
        #expect(DNSMessage.addresses(.a, in: Self.answer) == [[192, 0, 2, 1], [192, 0, 2, 2]])
        #expect(DNSMessage.addresses(.aaaa, in: Self.answer) == [[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]])
        // Cut anywhere, it says nothing; nor does it with a server's failure, or as a question. That there's no such name is an answer.
        for count in 0..<Self.answer.count { #expect(DNSMessage.addresses(.a, in: Array(Self.answer[..<count])) == nil, "\(count)") }
        for (offset, value) in [(3, 0x82), (3, 0x85), (2, 0x01)] as [(Int, UInt8)] {
            var other = Self.answer
            other[offset] = value
            #expect(DNSMessage.addresses(.a, in: other) == nil)
        }
        let noSuchName: [UInt8] = [0, 0, 0x81, 0x83, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0x61, 0, 0, 1, 0, 1]
        #expect(DNSMessage.addresses(.a, in: noSuchName) == [] && DNSMessage.addresses(.a, in: noSuchName.dropLast()) == nil)
    }

    /// Whatever a byte is changed to, the end is where it was.
    @Test func damage() {
        for offset in Self.answer.indices {
            for value in [0, 1, 0x3F, 0x40, 0xC0, 0xFF] as [UInt8] {
                var other = Self.answer
                other[offset] = value
                #expect(DNSMessage.addresses(.a, in: other)?.allSatisfy { $0.count == 4 } ?? true)
            }
        }
    }
}
