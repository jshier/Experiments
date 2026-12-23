internal import Bytes
internal import BytesCrypto

// Names in certificates: the host against subject alternative names (RFC 9525), and those names against issuers' name
// constraints (RFC 5280, 4.2.1.10). `GeneralName`s are IMPLICIT-tagged: `dNSName` [2], `iPAddress` [7].

/// The server a connection is for, from the URL's host: a DNS name, or an address when the text is one.
package struct HostIdentity: ~Escapable {
    /// The DNS name, without a trailing dot; empty when the host is an address.
    let name: RawSpan
    /// The address, or nil when the host is a name.
    package let address: IPAddressBytes?

    /// The identity of `host`: letters, digits, `-`, and `_` in labels of 1 to 63 bytes (an internationalized name in its
    /// ASCII form), an IPv4 address of four decimal numbers, or an IPv6 address, with brackets or without.
    ///
    /// - Throws: ``CertificateError/hostNameMismatch`` for anything else, a host that ends in a number but isn't an IPv4
    ///   address among it: no certificate can be for it.
    @_lifetime(copy host)
    package init(_ host: RawSpan) throws(CertificateError) {
        var text = host
        if text.byteCount >= 2, text.byte(at: 0) == UInt8(ascii: "["), text.byte(at: text.byteCount - 1) == UInt8(ascii: "]") {
            text = text.extracting(1..<(text.byteCount - 1))
            guard let address = IPAddressBytes(ipv6: text) else { throw .hostNameMismatch }
            self.address = address
            name = text.extracting(0..<0)
            return
        }
        if let address = IPAddressBytes(ipv4: text) ?? IPAddressBytes(ipv6: text) {
            self.address = address
            name = text.extracting(0..<0)
            return
        }
        if text.byteCount > 1, text.byte(at: text.byteCount - 1) == UInt8(ascii: ".") { text = text.extracting(droppingLast: 1) }
        guard Self.isHostName(text) else { throw .hostNameMismatch }
        address = nil
        name = text
    }

    /// Whether `text` is a host's DNS name, not ending in a number (which would be an address in another form).
    static func isHostName(_ text: RawSpan) -> Bool {
        guard text.byteCount >= 1, text.byteCount <= 253 else { return false }
        var labelStart = 0, isNumber = true
        for index in 0..<text.byteCount {
            let byte = text.byte(at: index)
            switch byte {
            case UInt8(ascii: "."):
                guard index > labelStart else { return false }
                labelStart = index + 1
                isNumber = true
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                break
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                isNumber = false
            default:
                return false
            }
            guard index - labelStart < 63 else { return false }
        }
        return labelStart < text.byteCount && !isNumber
    }

    /// Whether one of the subject alternative names in `value` (the extension's) is this host. Every name is read, so a
    /// malformed list is refused wherever its fault is.
    package func isNamed(in value: RawSpan) throws(CertificateError) -> Bool {
        var names = try GeneralNames(value), isNamed = false
        while let item = try names.next() {
            if let address {
                if item.tag == .ipAddress, address.isEqual(item.value) { isNamed = true }
            } else if item.tag == .dnsName, DNSName.matches(item.value, host: name) {
                isNamed = true
            }
        }
        return isNamed
    }
}

/// An IP address's bytes: 4 or 16.
package struct IPAddressBytes {
    private var bytes = InlineArray<16, UInt8>(repeating: 0)
    private var count: Int

    /// Four decimal numbers up to 255, without leading zeros (which some parsers read as octal).
    init?(ipv4 text: RawSpan) {
        count = 4
        guard Self.parseIPv4(text, into: &bytes, at: 0) else { return nil }
    }

    /// RFC 4291's text forms: groups of up to four hexadecimal digits, one `::` at most, and an IPv4 address at the end.
    /// No zone.
    init?(ipv6 text: RawSpan) {
        count = 16
        var filled = 0, gap: Int?
        var offset = 0
        guard text.byteCount >= 2 else { return nil }
        if text.byte(at: 0) == UInt8(ascii: ":") {
            guard text.byte(at: 1) == UInt8(ascii: ":") else { return nil }
            gap = 0
            offset = 2
        }
        while offset < text.byteCount {
            let start = offset
            var value = 0
            while offset < text.byteCount, offset - start < 4, let digit = Self.hexadecimal(text.byte(at: offset)) {
                value = value << 4 | digit
                offset += 1
            }
            guard offset > start else { return nil }
            if offset < text.byteCount, text.byte(at: offset) == UInt8(ascii: ".") {
                guard filled <= 12, Self.parseIPv4(text.extracting(start..<text.byteCount), into: &bytes, at: filled) else { return nil }
                filled += 4
                offset = text.byteCount
                break
            }
            guard filled <= 14 else { return nil }
            bytes[filled] = UInt8(value >> 8)
            bytes[filled + 1] = UInt8(value & 0xFF)
            filled += 2
            guard offset < text.byteCount else { break }
            // A colon, which something must follow: another group, or the one gap's second colon.
            guard text.byte(at: offset) == UInt8(ascii: ":"), offset + 1 < text.byteCount else { return nil }
            offset += 1
            if text.byte(at: offset) == UInt8(ascii: ":") {
                guard gap == nil else { return nil }
                gap = filled
                offset += 1
            }
        }
        if let gap {
            guard filled <= 14 else { return nil }
            // The groups after the gap move to the end.
            let moved = filled - gap
            for index in stride(from: moved - 1, through: 0, by: -1) {
                bytes[16 - moved + index] = bytes[gap + index]
            }
            for index in gap..<(16 - moved) {
                bytes[index] = 0
            }
        } else {
            guard filled == 16 else { return nil }
        }
    }

    private static func hexadecimal(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte) - 0x30
        case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte) - 0x57
        case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte) - 0x37
        default: nil
        }
    }

    private static func parseIPv4(_ text: RawSpan, into bytes: inout InlineArray<16, UInt8>, at start: Int) -> Bool {
        var part = 0, digits = 0, value = 0
        for index in 0..<text.byteCount {
            let byte = text.byte(at: index)
            if byte == UInt8(ascii: ".") {
                guard digits > 0, part < 3 else { return false }
                bytes[start + part] = UInt8(value)
                part += 1
                digits = 0
                value = 0
                continue
            }
            guard byte >= 0x30, byte <= 0x39, digits == 0 || value != 0 else { return false }
            value = value * 10 + Int(byte) - 0x30
            digits += 1
            guard value <= 255 else { return false }
        }
        guard part == 3, digits > 0 else { return false }
        bytes[start + 3] = UInt8(value)
        return true
    }

    /// Whether `other`, an `iPAddress` name's contents, is the same address: the same size and bytes.
    func isEqual(_ other: RawSpan) -> Bool { bytes.span.bytes.extracting(0..<count).bytesEqual(other) }
}

extension ASN1Tag {
    /// `GeneralName`'s `dNSName`: [2] IMPLICIT IA5String.
    static var dnsName: Self { contextSpecific(2, constructed: false) }
    /// `GeneralName`'s `iPAddress`: [7] IMPLICIT OCTET STRING.
    static var ipAddress: Self { contextSpecific(7, constructed: false) }

    /// Whether it's a `GeneralName`'s: `otherName` [0], `x400Address` [3], `directoryName` [4], and `ediPartyName` [5]
    /// constructed; `rfc822Name` [1], `dNSName` [2], `uniformResourceIdentifier` [6], `iPAddress` [7], and
    /// `registeredID` [8] primitive.
    var isGeneralName: Bool {
        switch rawValue {
        case 0xA0, 0x81, 0x82, 0xA3, 0xA4, 0xA5, 0x86, 0x87, 0x88: true
        default: false
        }
    }
}

/// The names of a subject alternative name extension, one at a time.
struct GeneralNames: ~Copyable, ~Escapable {
    private var reader: AlignedBytesReader

    /// - Throws: ``CertificateError/malformed`` if `value` isn't a sequence of one element or more.
    @_lifetime(copy value)
    init(_ value: RawSpan) throws(CertificateError) {
        var contents = value.extracting(0..<0)
        do throws(BytesError) {
            var outer = AlignedBytesReader(value)
            contents = try outer.readASN1Contents(.sequence)
            try outer.expectEnd()
        } catch {
            throw .malformed
        }
        guard contents.byteCount > 0 else { throw .malformed }
        reader = AlignedBytesReader(contents)
    }

    /// A name's tag and contents.
    struct Item: ~Escapable {
        let tag: ASN1Tag
        let value: RawSpan

        @_lifetime(copy value)
        init(tag: ASN1Tag, value: RawSpan) {
            self.tag = tag
            self.value = value
        }
    }

    /// The next name, or nil after the last.
    ///
    /// - Throws: ``CertificateError/malformed`` for an element that isn't a `GeneralName`, or an address of a size no
    ///   address has.
    @_lifetime(copy self)
    mutating func next() throws(CertificateError) -> Item? {
        guard !reader.isAtEnd else { return nil }
        guard let element = try? reader.readASN1Element(), element.tag.isGeneralName else { throw .malformed }
        if element.tag == .ipAddress, element.contents.count != 4, element.contents.count != 16 { throw .malformed }
        return Item(tag: element.tag, value: reader.span.extracting(element.contents))
    }
}

/// Comparing `dNSName`s.
package enum DNSName {
    /// Whether `text` can be compared as a name: ASCII without NULs or empty labels, so no dot first or last.
    static func isWellFormed(_ text: RawSpan) -> Bool {
        var previous = UInt8(ascii: ".")
        for index in 0..<text.byteCount {
            let byte = text.byte(at: index)
            guard byte != 0, byte < 0x80, byte != UInt8(ascii: ".") || previous != byte else { return false }
            previous = byte
        }
        return previous != UInt8(ascii: ".") // An empty name too.
    }

    /// Whether a certificate's `dNSName` is for `host`, a ``HostIdentity``'s name: equal without regard to ASCII case, or
    /// with `*` as its whole first label, for exactly one label of the host's, and at least two labels after it.
    package static func matches(_ name: RawSpan, host: RawSpan) -> Bool {
        guard isWellFormed(name) else { return false }
        guard isWildcard(name) else { return equalsIgnoringCase(name, host) }
        let rest = name.extracting(droppingFirst: 1) // ".example.com"
        guard firstDot(rest, from: 1) != nil, let hostDot = firstDot(host, from: 0), hostDot > 0 else { return false }
        return equalsIgnoringCase(rest, host.extracting(droppingFirst: hostDot))
    }

    static func isWildcard(_ name: RawSpan) -> Bool {
        name.byteCount > 2 && name.byte(at: 0) == UInt8(ascii: "*") && name.byte(at: 1) == UInt8(ascii: ".")
    }

    static func firstDot(_ text: RawSpan, from start: Int) -> Int? {
        for index in start..<max(start, text.byteCount) where text.byte(at: index) == UInt8(ascii: ".") {
            return index
        }
        return nil
    }

    static func equalsIgnoringCase(_ a: RawSpan, _ b: RawSpan) -> Bool {
        guard a.byteCount == b.byteCount else { return false }
        for index in 0..<a.byteCount where a.byte(at: index).asciiLowercased != b.byte(at: index).asciiLowercased {
            return false
        }
        return true
    }

    /// Whether `name` ends in `suffix`, without regard to case.
    static func hasSuffix(_ name: RawSpan, _ suffix: RawSpan) -> Bool {
        name.byteCount >= suffix.byteCount && equalsIgnoringCase(name.extracting(droppingFirst: name.byteCount - suffix.byteCount), suffix)
    }

    /// Whether `name` is `base` or under it. `base` is empty (every name), a name, or a name after a dot (only names under
    /// it, as OpenSSL reads that form, which RFC 5280 doesn't define for `dNSName`).
    static func isWithin(_ name: RawSpan, _ base: RawSpan) -> Bool {
        if base.byteCount == 0 { return true }
        if base.byte(at: 0) == UInt8(ascii: ".") { return name.byteCount > base.byteCount && hasSuffix(name, base) }
        guard hasSuffix(name, base) else { return false }
        return name.byteCount == base.byteCount || name.byte(at: name.byteCount - base.byteCount - 1) == UInt8(ascii: ".")
    }

    /// Whether `name` could be for a host that is `base` or under it: as ``isWithin(_:_:)``, `base` itself included when it's
    /// written after a dot, and a wildcard's names each considered (`*.example.com` is for `a.example.com`).
    static func mayBeWithin(_ name: RawSpan, _ base: RawSpan) -> Bool {
        let base = base.byteCount > 0 && base.byte(at: 0) == UInt8(ascii: ".") ? base.extracting(droppingFirst: 1) : base
        if isWithin(name, base) { return true }
        guard isWildcard(name), let dot = firstDot(base, from: 0) else { return false }
        return equalsIgnoringCase(name.extracting(droppingFirst: 1), base.extracting(droppingFirst: dot))
    }
}

/// A name constraints extension (RFC 5280, 4.2.1.10), for `dNSName` and `iPAddress`.
package struct NameConstraints: ~Escapable {
    private let value: RawSpan
    private let isCritical: Bool

    /// Checks the extension's form.
    ///
    /// - Throws: ``CertificateError/malformed`` for anything but RFC 5280's structure;
    ///   ``CertificateError/unsupportedCriticalExtension`` for a constraint on another type of name in a critical extension.
    @_lifetime(copy value)
    package init(_ value: RawSpan, isCritical: Bool) throws(CertificateError) {
        self.value = value
        self.isCritical = isCritical
        var comparisons = Int.max
        _ = try violates(tag: nil, name: value.extracting(0..<0), comparisons: &comparisons)
    }

    /// Checks every `dNSName` and `iPAddress` among a certificate's subject alternative names (the extension's value).
    ///
    /// - Parameter comparisons: How many names and constraints may still be read, less those read.
    /// - Throws: ``CertificateError/nameConstraintViolation`` for a name outside the permitted ones of its type or inside an
    ///   excluded one, or once `comparisons` run out; ``CertificateError/malformed`` for malformed names.
    package func check(names: RawSpan, comparisons: inout Int) throws(CertificateError) {
        var names = try GeneralNames(names)
        while let item = try names.next() {
            comparisons -= 1
            guard comparisons >= 0 else { throw .nameConstraintViolation }
            guard item.tag == .dnsName || item.tag == .ipAddress else { continue }
            if try violates(tag: item.tag, name: item.value, comparisons: &comparisons) { throw .nameConstraintViolation }
        }
    }

    /// Reads every constraint, comparing the name with those of its type (with no `tag`, only reading).
    private func violates(tag: ASN1Tag?, name: RawSpan, comparisons: inout Int) throws(CertificateError) -> Bool {
        var isConstrained = false, isPermitted = false, isExcluded = false
        var isUnsupported = false
        do throws(BytesError) {
            var outer = AlignedBytesReader(value)
            var lists = try outer.readASN1(.sequence)
            try outer.expectEnd()
            guard !lists.isAtEnd else { throw .invalidValue }
            for number: UInt8 in 0...1 where lists.nextASN1Tag == .contextSpecific(number, constructed: true) {
                var subtrees = try lists.readASN1(.contextSpecific(number, constructed: true))
                guard !subtrees.isAtEnd else { throw .invalidValue }
                while !subtrees.isAtEnd {
                    var subtree = try subtrees.readASN1(.sequence)
                    let element = try subtree.readASN1Element()
                    // `minimum` is 0, its default, which DER leaves out, and `maximum` is absent (RFC 5280).
                    try subtree.expectEnd()
                    let base = subtree.span.extracting(element.contents)
                    guard element.tag.isGeneralName else { throw .invalidValue }
                    switch element.tag {
                    case .dnsName:
                        let isSuffix = base.byteCount > 0 && base.byte(at: 0) == UInt8(ascii: ".")
                        guard base.byteCount == 0 || DNSName.isWellFormed(isSuffix ? base.extracting(droppingFirst: 1) : base),
                              !base.containsByte(where: { $0.matching(UInt8(ascii: "*")) }) else { throw .invalidValue }
                    case .ipAddress:
                        guard Self.isAddressRange(base) else { throw .invalidValue }
                    default:
                        if isCritical { isUnsupported = true }
                    }
                    comparisons -= 1 // Read, if not compared: a list of any type of name can be long.
                    guard comparisons >= 0 else { throw .limitExceeded }
                    guard let tag, element.tag == tag else { continue }
                    if number == 0 {
                        isConstrained = true
                        if tag == .dnsName ? DNSName.isWithin(name, base) : Self.contains(base, address: name) { isPermitted = true }
                    } else if tag == .dnsName ? DNSName.mayBeWithin(name, base) : Self.contains(base, address: name) {
                        isExcluded = true
                    }
                }
            }
            try lists.expectEnd()
        } catch {
            throw error == .limitExceeded ? .nameConstraintViolation : .malformed
        }
        if isUnsupported { throw .unsupportedCriticalExtension }
        // A name that can't be compared is outside any constraint on names, and inside any exclusion.
        if tag == .dnsName, !DNSName.isWellFormed(name) { return true }
        return isExcluded || (isConstrained && !isPermitted)
    }

    /// Whether `base` is an address and a mask of the same size, the mask a prefix's.
    private static func isAddressRange(_ base: RawSpan) -> Bool {
        guard base.byteCount == 8 || base.byteCount == 32 else { return false }
        let size = base.byteCount / 2
        var isPastPrefix = false
        for index in size..<(2 * size) {
            let byte = base.byte(at: index)
            if isPastPrefix ? byte != 0 : (~byte & (~byte &+ 1)) != 0 { return false }
            if byte != 0xFF { isPastPrefix = true }
        }
        return true
    }

    /// Whether `address` is in the range `base`: an address of the other family isn't.
    private static func contains(_ base: RawSpan, address: RawSpan) -> Bool {
        let size = address.byteCount
        guard base.byteCount == 2 * size else { return false }
        for index in 0..<size where (base.byte(at: index) ^ address.byte(at: index)) & base.byte(at: size + index) != 0 {
            return false
        }
        return true
    }
}
