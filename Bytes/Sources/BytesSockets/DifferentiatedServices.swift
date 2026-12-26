internal import Bytes

/// The names of what packets can ask of a network (RFC 2474, 2597, 3246).
public enum DifferentiatedServices {
    /// `AF11`–`AF43`, `CS0`–`CS7`, or `EF`, whatever the case, as the byte of the IP header: the code point, and two bits of 0 after it.
    ///
    /// - Returns: `nil` for any other name.
    public static func trafficClass(named name: some StringProtocol) -> UInt8? {
        var bytes = InlineArray<4, UInt8>(repeating: 0), count = 0
        for byte in name.utf8 {
            guard count < 4 else { return nil }
            bytes[count] = byte.asciiLowercased
            count += 1
        }
        let first = bytes[2] &- UInt8(ascii: "0"), second = bytes[3] &- UInt8(ascii: "0")
        return switch (count, bytes[0], bytes[1]) {
        case (2, UInt8(ascii: "e"), UInt8(ascii: "f")): 46 << 2
        case (3, UInt8(ascii: "c"), UInt8(ascii: "s")) where first <= 7: first << 5
        case (4, UInt8(ascii: "a"), UInt8(ascii: "f")) where 1...4 ~= first && 1...3 ~= second: first << 5 | second << 3
        default: nil
        }
    }
}
