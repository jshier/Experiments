import Bytes

// Numeric hosts: an address's text to its value, for connecting without a resolver and for normalizing URLs.

public extension HTTPHost {
    /// The address `text` spells as four decimal octets (``Kind/ipv4``), the first in the high byte, or `nil`.
    static func ipv4Address(_ text: RawSpan) -> UInt32? {
        guard isIPv4(text) else { return nil }
        var address: UInt32 = 0, octet: UInt32 = 0
        for offset in 0..<text.byteCount {
            let byte = text.byte(at: offset)
            if byte == 0x2E {
                address = address &<< 8 | octet
                octet = 0
            } else {
                octet = octet &* 10 &+ UInt32(byte &- 0x30)
            }
        }
        return address &<< 8 | octet
    }

    /// The eight groups of the IPv6 address `text` spells (``Kind/ipv6``, without brackets or a zone), or `nil`.
    static func ipv6Address(_ text: RawSpan) -> SIMD8<UInt16>? {
        guard isIPv6(text) else { return nil }
        // Checked: at most eight groups, each of 1–4 digits, one `::`, and an IPv4 address only at the end.
        var groups = SIMD8<UInt16>(repeating: 0)
        var count = 0, gap = -1, groupStart = 0
        var group: UInt16 = 0
        var position = 0
        while position < text.byteCount {
            let byte = text.byte(at: position)
            if byte == 0x3A {
                if position > groupStart {
                    groups[count] = group
                    count &+= 1
                    group = 0
                } else {
                    gap = count
                }
                groupStart = position &+ 1
            } else if byte == 0x2E {
                guard let tail = ipv4Address(text.extracting(droppingFirst: groupStart)) else { return nil }
                groups[count] = UInt16(truncatingIfNeeded: tail &>> 16)
                groups[count &+ 1] = UInt16(truncatingIfNeeded: tail)
                count &+= 2
                groupStart = text.byteCount
                break
            } else {
                group = group &<< 4 | UInt16(HTTPPercentEncoding.hexValue(byte))
            }
            position &+= 1
        }
        if text.byteCount > groupStart {
            groups[count] = group
            count &+= 1
        }
        guard gap >= 0 else { return groups }
        // The groups after `::` belong at the end.
        var expanded = SIMD8<UInt16>(repeating: 0)
        for index in 0..<gap {
            expanded[index] = groups[index]
        }
        for index in gap..<count {
            expanded[8 &- count &+ index] = groups[index]
        }
        return expanded
    }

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

extension HTTPHost {
    /// Writes `address` as four decimal octets.
    static func write(ipv4 address: UInt32, to writer: inout AlignedBytesWriter) throws(BytesError) {
        for shift in [24, 16, 8, 0] as InlineArray<4, UInt32> {
            if shift < 24 { try writer.write(0x2E as UInt8) }
            try FieldGrammar.writeNumber(Int(address &>> shift & 0xFF), to: &writer)
        }
    }

    /// Writes `address` in its canonical form (RFC 5952): lowercase, no leading zeros, `::` for the first of the longest
    /// runs of two zero groups or more, and the last 32 bits as IPv4 for mapped and compatible addresses (as `inet_ntop`).
    static func write(ipv6 address: SIMD8<UInt16>, to writer: inout AlignedBytesWriter) throws(BytesError) {
        var runStart = -1, runCount = 1, index = 0
        while index < 8 {
            guard address[index] == 0 else { index &+= 1; continue }
            let start = index
            while index < 8, address[index] == 0 {
                index &+= 1
            }
            if index &- start > runCount { (runStart, runCount) = (start, index &- start) }
        }
        let endsWithIPv4 = runStart == 0 && (runCount == 6 || runCount == 5 && address[5] == 0xFFFF)
        index = 0
        while index < 8 {
            if index == runStart {
                try writer.write("::")
                index &+= runCount
                continue
            }
            if index > 0, index != runStart &+ runCount || runStart < 0 { try writer.write(0x3A as UInt8) }
            if index == 6, endsWithIPv4 {
                return try write(ipv4: UInt32(address[6]) &<< 16 | UInt32(address[7]), to: &writer)
            }
            let group = address[index]
            try writer.write(group, asciiHexDigits: max(1, (19 &- group.leadingZeroBitCount) &>> 2))
            index &+= 1
        }
    }
}
