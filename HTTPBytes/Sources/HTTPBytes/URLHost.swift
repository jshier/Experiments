import Bytes

// Numeric hosts: an address's text to its value, for connecting without a resolver and for normalizing URLs.

public extension HTTPHost {
    /// The address `text` spells in any of the forms `inet_aton` takes, as curl and browsers read a host that starts with
    /// a digit: one to four numbers, each decimal, octal (`0…`), or hexadecimal (`0x…`), the last filling the bytes that
    /// are left (`127.1`, `0x7f000001`), and one dot after them ignored. `nil` for a name.
    static func looseIPv4Address(_ text: RawSpan) -> UInt32? {
        let count = text.byteCount
        guard count > 0, text.byte(at: 0).isASCIIDigit else { return nil }
        var parts = SIMD4<UInt32>(repeating: 0)
        var last = 0, position = 0
        while true {
            var radix: UInt64 = 10
            if position < count, text.byte(at: position) == 0x30 {
                radix = 8
                if position &+ 1 < count, text.byte(at: position &+ 1) | 0x20 == 0x78 {
                    radix = 16
                    position &+= 2
                }
            }
            let start = position
            var value: UInt64 = 0
            while position < count, case let digit = UInt64(HTTPPercentEncoding.hexValue(text.byte(at: position))), digit < radix {
                value = value &* radix &+ digit
                guard value <= UInt64(UInt32.max) else { return nil }
                position &+= 1
            }
            if position == start {
                // Nothing after a dot: the dot is ignored. (`0x` alone isn't a number.)
                guard last > 0, position == count, radix != 16 else { return nil }
                last &-= 1
                break
            }
            parts[last] = UInt32(truncatingIfNeeded: value)
            if position == count { break }
            guard text.byte(at: position) == 0x2E else { return nil }
            position &+= 1
            if last == 3 {
                guard position == count else { return nil }
                break
            }
            last &+= 1
        }
        // Each part but the last is one byte; the last fills the rest.
        var address: UInt32 = 0
        for index in 0..<last {
            guard parts[index] <= 0xFF else { return nil }
            address |= parts[index] &<< UInt32(24 &- 8 &* index)
        }
        guard parts[last] <= UInt32.max &>> UInt32(8 &* last) else { return nil }
        return address | parts[last]
    }
}
