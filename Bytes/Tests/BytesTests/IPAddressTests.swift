import Bytes
import BytesTestSupport
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Addresses against the system's `inet_pton` and `inet_ntop`.
@Suite struct IPAddressTests {
    /// What `inet_pton` reads, 4 or 16 bytes.
    private func system(_ text: [UInt8], v6: Bool) -> [UInt8]? {
        var result = [UInt8](repeating: 0, count: v6 ? 16 : 4)
        // Unsafe: a C string and the room for an address. Safe: it ends in a zero, and the room is the family's size.
        let parsed = (text + [0]).map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { text in
            result.withUnsafeMutableBytes { unsafe inet_pton(v6 ? AF_INET6 : AF_INET, text.baseAddress!, $0.baseAddress!) }
        }
        return parsed == 1 ? result : nil
    }

    /// What `inet_ntop` writes.
    private func systemText(_ bytes: [UInt8]) -> String {
        var text = [CChar](repeating: 0, count: 64)
        // Unsafe: as above, the other way round. Safe: 64 bytes hold any address, and the text ends in a zero.
        return bytes.withUnsafeBytes { bytes in
            text.withUnsafeMutableBufferPointer { text in
                unsafe String(cString: inet_ntop(bytes.count == 16 ? AF_INET6 : AF_INET, bytes.baseAddress!, text.baseAddress!, 64))
            }
        }
    }

    /// Whether `text` reads as the system reads it, but for what only macOS takes: zeros before a number, more than four digits in a group, zones.
    private func check(_ text: [UInt8]) -> Bool {
        if isLoose(text) { return IPAddress(parsing: text.span.bytes) == nil }
        let v4 = IPAddress(ipv4: text.span.bytes), v6 = IPAddress(ipv6: text.span.bytes)
        return v4?.bytes == system(text, v6: false) && v6?.bytes == system(text, v6: true) && IPAddress(parsing: text.span.bytes) == (v4 ?? v6)
    }

    private func isLoose(_ text: [UInt8]) -> Bool {
        if text.contains(UInt8(ascii: "%")) { return true }
        let parts = text.split(omittingEmptySubsequences: true) { !$0.isASCIIHexDigit }
        let isDotted = text.contains(UInt8(ascii: "."))
        return parts.contains { $0.count > 4 } || isDotted && dotted(text).contains { $0.count > 1 && $0.first == UInt8(ascii: "0") }
    }

    /// The numbers beside dots.
    private func dotted(_ text: [UInt8]) -> [ArraySlice<UInt8>] {
        text[(text.lastIndex(of: UInt8(ascii: ":")).map { $0 + 1 } ?? 0)...].split(separator: UInt8(ascii: "."))
    }

    @Test(arguments: [
        "", "0", "1.2.3.4", "255.255.255.255", "256.1.1.1", "1.2.3", "1.2.3.4.", ".1.2.3.4", "1..2.3", "01.2.3.4", "1.2.3.00", "0.0.0.0", "1.2.3.4.5",
        "0x7f.1.1.1", "1.2.3.4 ", "::", ":", ":::", "::1", "1::", "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8", "1::3:4:5:6:7:8", "1:2:3:4:5:6:7:8::",
        "1:2:3:4::5:6:7:8", "::1:2:3:4:5:6:7:8", "1::2::3", "12345::", "::ffff:1.2.3.4", "::1.2.3.4", "1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "1:2:3:4:5::1.2.3.4",
        "1:2:3:4:5:6::1.2.3.4", "::1.2.3", "::1.2.3.4:5", "::01.2.3.4", "1:", "1:2", "fe80::1%en0", "[::1]", "::g", "FFFF::aBcD", "0:0:0:0:0:0:0:0", "::12345", "1:2:3:4:5:6:7:",
    ])
    func formsAreTheSystems(_ text: String) {
        #expect(check(Array(text.utf8)), "\(text)")
    }

    @Test func randomTextIsReadAsTheSystemReadsIt() {
        var random = SplitMix64(seed: 5)
        let alphabet = Array("::::....0123456789afF01".utf8)
        for _ in 0..<20000 {
            // A valid address with a few bytes changed, added, or removed: nearly all the interesting ones are close to valid.
            let isV6 = Bool.random(using: &random)
            let value = UInt128.random(in: 0 ... .max, using: &random) & UInt128.random(in: 0 ... .max, using: &random) &<< UInt128.random(in: 0..<128, using: &random)
            var text = Array((isV6 ? IPAddress(ipv6: value) : IPAddress(ipv4: UInt32(truncatingIfNeeded: value &>> 64))).description.utf8)
            for _ in 0..<Int.random(in: 0...3, using: &random) where !text.isEmpty {
                let index = Int.random(in: 0..<text.count, using: &random), byte = alphabet.randomElement(using: &random)!
                switch random.next() % 3 {
                case 0: text[index] = byte
                case 1: text.insert(byte, at: index)
                default: text.remove(at: index)
                }
            }
            guard check(text) else {
                Issue.record("\(String(decoding: text, as: UTF8.self))")
                return
            }
        }
    }

    @Test func textIsTheSystems() {
        var random = SplitMix64(seed: 6)
        for _ in 0..<5000 {
            // Groups of zeros in every arrangement.
            let zeros = random.next()
            var bytes = (0..<16).map { zeros >> ($0 / 2) & 1 == 0 ? 0 : UInt8.random(in: 0...255, using: &random) }
            if zeros >> 8 & 7 == 0 { bytes.replaceSubrange(0..<12, with: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255]) }
            for bytes in [bytes, Array(bytes[4..<8])] {
                let address = IPAddress(bytes: bytes.span.bytes)
                #expect(address?.description == systemText(bytes))
                #expect(address?.bytes == bytes)
            }
        }
        let three: [UInt8] = [1, 2, 3]
        #expect(IPAddress(bytes: three.span.bytes) == nil)
    }

    @Test func blocks() throws {
        func address(_ text: StaticString) throws -> IPAddress {
            let address = IPAddress(parsing: text.bytes)
            return try #require(address)
        }
        let host = try address("192.0.2.129")
        #expect(try host.isInBlock(address("192.0.2.0"), prefixLength: 24))
        #expect(try !host.isInBlock(address("192.0.2.0"), prefixLength: 25))
        #expect(try host.isInBlock(address("1.1.1.1"), prefixLength: 0))
        #expect(host.isInBlock(host, prefixLength: 32))
        #expect(try !host.isInBlock(address("::"), prefixLength: 0))
        #expect(try address("2001:db8::1").isInBlock(address("2001:db8::"), prefixLength: 127) == true)
        #expect(try address("2001:db8::2").isInBlock(address("2001:db8::"), prefixLength: 127) == false)
        #expect(try address("::ffff:1.2.3.4") != address("1.2.3.4"))
        let bytes: [UInt8] = [192, 0, 2, 129]
        #expect(host.hasBytes(bytes.span.bytes) && !host.hasBytes(bytes.span.bytes.extracting(0..<3)))
    }
}
