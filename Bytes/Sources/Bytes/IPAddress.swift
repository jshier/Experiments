// IP addresses as text and as bytes: URLs' hosts, certificates' names, what a socket connects to.

/// An IPv4 or IPv6 address.
///
/// ```swift
/// guard let address = IPAddress(parsing: host.span.bytes) else { return resolve(host) }
/// ```
///
/// The text forms are strict, `inet_pton`'s: four decimal numbers without leading zeros, or RFC 4291's groups with at most one `::` and an
/// IPv4 address at the end if anything. No brackets, zone, or port, and none of `inet_aton`'s short, octal, or hexadecimal forms. Written, an
/// address is in its canonical form (RFC 5952), as `inet_ntop` writes it.
@frozen
public struct IPAddress: Hashable, Sendable {
    /// The address as a number, the first byte the most significant; IPv4's in the low 32 bits.
    public let value: UInt128
    /// Whether it's an IPv4 address. (An IPv4-mapped one, `::ffff:192.0.2.1`, is an IPv6 address.)
    public let isIPv4: Bool

    /// The IPv4 address whose first byte is `value`'s most significant.
    @inlinable
    public init(ipv4 value: UInt32) {
        self.value = UInt128(value)
        isIPv4 = true
    }

    /// The IPv6 address whose first byte is `value`'s most significant.
    @inlinable
    public init(ipv6 value: UInt128) {
        self.value = value
        isIPv4 = false
    }

    /// The address `bytes` are, 4 or 16 in network order; `nil` for any other number.
    @inlinable
    public init?(bytes: RawSpan) {
        guard bytes.byteCount == 4 || bytes.byteCount == 16 else { return nil }
        var value: UInt128 = 0
        for offset in 0..<bytes.byteCount { value = value &<< 8 | UInt128(bytes.byte(at: offset)) }
        self.value = value
        isIPv4 = bytes.byteCount == 4
    }

    /// How many bytes it has: 4 or 16.
    @inlinable
    public var byteCount: Int { isIPv4 ? 4 : 16 }

    /// The highest bit's index, plus one: 32 or 128, the longest prefix a block can have.
    @inlinable
    public var bitWidth: Int { isIPv4 ? 32 : 128 }

    /// Whether it's in the block of addresses with `block`'s first `prefixLength` bits (`192.0.2.0/24`), of the same family.
    ///
    /// - Precondition: `prefixLength` is 0 through ``bitWidth``.
    @inlinable
    public func isInBlock(_ block: IPAddress, prefixLength: Int) -> Bool {
        guard isIPv4 == block.isIPv4 else { return false }
        precondition(prefixLength >= 0 && prefixLength <= bitWidth, "A prefix longer than the address")
        return (value ^ block.value) >> (bitWidth - prefixLength) == 0
    }

    /// Whether `bytes` are the address's, in network order.
    @inlinable
    public func hasBytes(_ bytes: RawSpan) -> Bool { IPAddress(bytes: bytes) == self }
}

// MARK: - From text

public extension IPAddress {
    /// The address `text` spells, of either family; `nil` for anything else.
    @inlinable
    init?(parsing text: RawSpan) {
        // The third byte of an IPv6 address may still be a digit, but its first colon is at most at the fifth.
        if let address = Self(ipv4: text) ?? Self(ipv6: text) { self = address } else { return nil }
    }

    /// The address `text` spells as four decimal numbers up to 255, without leading zeros (which some parsers read as octal).
    @inlinable
    init?(ipv4 text: RawSpan) {
        guard let value = Self._ipv4(text, from: 0) else { return nil }
        self.init(ipv4: value)
    }

    /// The address `text` spells in RFC 4291's forms.
    init?(ipv6 text: RawSpan) {
        let count = text.byteCount
        // The longest has 45 bytes. (The shortest is `::`.)
        guard count >= 2, count <= 45 else { return nil }
        var value: UInt128 = 0
        var groupCount = 0, gap = -1, offset = 0
        if text.byte(at: 0) == 0x3A {
            guard text.byte(at: 1) == 0x3A else { return nil }
            gap = 0
            offset = 2
        }
        while offset < count {
            let start = offset
            var group: UInt32 = 0
            while offset < count, let digit = text.byte(at: offset).asciiHexDigitValue {
                guard offset &- start < 4 else { return nil }
                group = group &<< 4 | UInt32(digit)
                offset &+= 1
            }
            guard offset > start else { return nil }
            if offset < count, text.byte(at: offset) == 0x2E {
                guard groupCount <= 6, let tail = Self._ipv4(text, from: start) else { return nil }
                value = value &<< 32 | UInt128(tail)
                groupCount &+= 2
                break
            }
            guard groupCount < 8 else { return nil }
            value = value &<< 16 | UInt128(group)
            groupCount &+= 1
            guard offset < count else { break }
            // A colon, which something must follow: another group, or the one gap's second colon.
            guard text.byte(at: offset) == 0x3A, offset &+ 1 < count else { return nil }
            offset &+= 1
            if text.byte(at: offset) == 0x3A {
                guard gap < 0 else { return nil }
                gap = groupCount
                offset &+= 1
            }
        }
        if gap >= 0 {
            // `::` stands for at least one group. Those after it stay at the end, those before it move to the front.
            guard groupCount < 8 else { return nil }
            let tailBits = 16 * (groupCount - gap)
            let tail = value & ((1 << tailBits) - 1)
            value = (value >> tailBits) << (128 - 16 * gap) | tail
        } else if groupCount != 8 {
            return nil
        }
        self.init(ipv6: value)
    }

    /// Four numbers from `start` to the end of `text`.
    @inlinable
    internal static func _ipv4(_ text: RawSpan, from start: Int) -> UInt32? {
        var value: UInt32 = 0, part: UInt32 = 0
        var digitCount = 0, dotCount = 0
        for offset in start..<text.byteCount {
            let byte = text.byte(at: offset)
            if byte == 0x2E {
                guard digitCount > 0, dotCount < 3 else { return nil }
                value = value &<< 8 | part
                part = 0
                digitCount = 0
                dotCount &+= 1
                continue
            }
            // After a zero, no digit.
            guard let digit = byte.asciiDigitValue, digitCount == 0 || part != 0 else { return nil }
            part = part &* 10 &+ UInt32(digit)
            guard part <= 255 else { return nil }
            digitCount &+= 1
        }
        guard dotCount == 3, digitCount > 0 else { return nil }
        return value &<< 8 | part
    }
}

// MARK: - To text and bytes

public extension IPAddress {
    /// The most bytes an address's text has.
    @inlinable
    static var maximumTextByteCount: Int { 45 }

    /// The address's 4 or 16 bytes, in network order.
    @inlinable
    var bytes: [UInt8] {
        (0..<byteCount).map { UInt8(truncatingIfNeeded: value &>> UInt128(8 &* (byteCount &- 1 &- $0))) }
    }

    /// Where the longest run of two or more zero groups starts, the first of them, and its length; -1 without one.
    internal var _gap: (start: Int, count: Int) {
        var best = (start: -1, count: 1), index = 0
        while index < 8 {
            guard _group(index) == 0 else { index &+= 1; continue }
            let start = index
            while index < 8, _group(index) == 0 { index &+= 1 }
            if index &- start > best.count { best = (start, index &- start) }
        }
        return best
    }

    internal func _group(_ index: Int) -> UInt16 { UInt16(truncatingIfNeeded: value &>> UInt128(112 &- 16 &* index)) }

    internal static func _write(ipv4 value: UInt32, to writer: inout AlignedBytesWriter) throws(BytesError) {
        for shift in [24, 16, 8, 0] as InlineArray<4, UInt32> {
            try writer.write(asciiDecimal: Int(value &>> shift & 0xFF))
            if shift > 0 { try writer.write(0x2E as UInt8) }
        }
    }
}

public extension AlignedBytesWriter {
    /// Writes `address` as text, in its canonical form (RFC 5952): lowercase, no leading zeros, `::` for the first of the longest runs of two zero
    /// groups or more, and the last 32 bits as IPv4 for mapped and compatible addresses (as `inet_ntop`).
    ///
    /// - Throws: ``BytesError/insufficientCapacity`` if it doesn't fit (``IPAddress/maximumTextByteCount`` always do); part of it may be written.
    mutating func write(_ address: IPAddress) throws(BytesError) {
        if address.isIPv4 { return try IPAddress._write(ipv4: UInt32(truncatingIfNeeded: address.value), to: &self) }
        let gap = address._gap
        let endsWithIPv4 = gap.start == 0 && (gap.count == 6 || gap.count == 5 && address._group(5) == 0xFFFF)
        var index = 0
        while index < 8 {
            if index == gap.start {
                try write("::")
                index &+= gap.count
                continue
            }
            if index > 0, gap.start < 0 || index != gap.start &+ gap.count { try write(0x3A as UInt8) }
            if index == 6, endsWithIPv4 { return try IPAddress._write(ipv4: UInt32(truncatingIfNeeded: address.value), to: &self) }
            let group = address._group(index)
            try write(group, asciiHexDigits: max(1, (19 &- group.leadingZeroBitCount) &>> 2))
            index &+= 1
        }
    }
}

extension IPAddress: CustomStringConvertible {
    /// The address in its canonical form.
    public var description: String {
        var text = InlineArray<48, UInt8>(repeating: 0)
        var span = text.mutableSpan
        var writer = AlignedBytesWriter(&span)
        // Always fits: 45 bytes at most.
        do throws(BytesError) { try writer.write(self) } catch { return "" }
        let count = writer.byteCount
        return String(decoding: (0..<count).map { text[$0] }, as: UTF8.self)
    }
}
