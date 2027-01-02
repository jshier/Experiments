package import Bytes
public import BytesCrypto

// Names in certificates: the host against subject alternative names (RFC 9525), and those names and the subject against issuers' name
// constraints (RFC 5280, 4.2.1.10).

/// The server a connection is for, from the URL's host: a DNS name, or an address when the text is one.
package struct HostIdentity: ~Escapable {
    /// The DNS name, without a trailing dot; empty when the host is an address.
    let name: RawSpan
    /// The address, or nil when the host is a name.
    package let address: IPAddress?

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
            guard let address = IPAddress(ipv6: text) else { throw .hostNameMismatch }
            self.address = address
            name = text.extracting(0..<0)
            return
        }
        if let address = IPAddress(parsing: text) {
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
            case _ where byte.isASCIIDigit:
                break
            case _ where byte.isASCIILetter, UInt8(ascii: "-"), UInt8(ascii: "_"):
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
                if item.tag == .ipAddress, address.hasBytes(item.value) { isNamed = true }
            } else if item.tag == .dnsName, DNSName.matches(item.value, host: name) {
                isNamed = true
            }
        }
        return isNamed
    }
}

public extension X509Certificate {
    /// The first of the certificate's alternative names that's `host`'s, as it's written there, a wildcard among them; for an address `host` itself. Nil if none is, or if they
    /// or `host` can't be read.
    ///
    /// For showing it to people: whether the certificate is good for `host` is ``CertificateVerifier``'s to say, which goes by the same names.
    ///
    /// - Parameter host: As in ``CertificateVerifier/verify(chain:host:unixTime:)``.
    func alternativeName(for host: RawSpan) -> String? {
        guard let list = self.extension(.subjectAlternativeName) else { return nil }
        do {
            let identity = try HostIdentity(host)
            guard try identity.isNamed(in: list.value) else { return nil }
            if identity.address != nil { return String(decoding: [UInt8](copying: host), as: UTF8.self) }
            var names = try GeneralNames(list.value)
            while let item = try names.next() {
                if item.tag == .dnsName, DNSName.matches(item.value, host: identity.name) { return String(decoding: [UInt8](copying: item.value), as: UTF8.self) }
            }
        } catch {}
        return nil
    }
}

extension ASN1Tag {
    /// `GeneralName`'s `dNSName`: [2] IMPLICIT IA5String.
    static var dnsName: Self { contextSpecific(2, constructed: false) }
    /// `GeneralName`'s `iPAddress`: [7] IMPLICIT OCTET STRING.
    static var ipAddress: Self { contextSpecific(7, constructed: false) }
    /// `otherName`: [0] IMPLICIT, a type's identifier and a value.
    static var otherName: Self { contextSpecific(0, constructed: true) }
    /// An email address: [1] IMPLICIT IA5String.
    static var rfc822Name: Self { contextSpecific(1, constructed: false) }
    /// `directoryName`: [4] EXPLICIT Name, as a CHOICE's tag is.
    static var directoryName: Self { contextSpecific(4, constructed: true) }
    /// A URI: [6] IMPLICIT IA5String.
    static var uniformResourceIdentifier: Self { contextSpecific(6, constructed: false) }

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
        guard isWildcard(name) else { return name.equalsIgnoringASCIICase(host) }
        let rest = name.extracting(droppingFirst: 1) // ".example.com"
        guard firstDot(rest, from: 1) != nil, let hostDot = firstDot(host, from: 0), hostDot > 0 else { return false }
        return rest.equalsIgnoringASCIICase(host.extracting(droppingFirst: hostDot))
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

    /// Whether `name` is `base` or under it. `base` is empty (every name), a name, or a name after a dot (only names under
    /// it, as OpenSSL reads that form, which RFC 5280 doesn't define for `dNSName`).
    static func isWithin(_ name: RawSpan, _ base: RawSpan) -> Bool {
        if base.byteCount == 0 { return true }
        if base.byte(at: 0) == UInt8(ascii: ".") { return name.byteCount > base.byteCount && name.hasSuffixIgnoringASCIICase(base) }
        guard name.hasSuffixIgnoringASCIICase(base) else { return false }
        return name.byteCount == base.byteCount || name.byte(at: name.byteCount - base.byteCount - 1) == UInt8(ascii: ".")
    }

    /// Whether `name` could be for a host that is `base` or under it: as ``isWithin(_:_:)``, `base` itself included when it's
    /// written after a dot, and a wildcard's names each considered (`*.example.com` is for `a.example.com`).
    static func mayBeWithin(_ name: RawSpan, _ base: RawSpan) -> Bool {
        let base = base.byteCount > 0 && base.byte(at: 0) == UInt8(ascii: ".") ? base.extracting(droppingFirst: 1) : base
        if isWithin(name, base) { return true }
        guard isWildcard(name), let dot = firstDot(base, from: 0) else { return false }
        return name.extracting(droppingFirst: 1).equalsIgnoringASCIICase(base.extracting(droppingFirst: dot))
    }
}

/// A name constraints extension (RFC 5280, 4.2.1.10): what every name of a kind must be in, and what none may be in. It holds whether it's critical or not.
///
/// A name that can't be read, or compared, is inside whatever is excluded, and outside whatever is permitted.
package struct NameConstraints: ~Escapable {
    private let value: RawSpan

    /// Checks the extension's form: once for all the names that are compared with it, as it may be long, and they many.
    ///
    /// - Throws: ``CertificateError/malformed`` for anything but RFC 5280's structure.
    @_lifetime(copy value)
    package init(_ value: RawSpan) throws(CertificateError) {
        self.value = value
        var comparisons = Int.max
        _ = try violates(tag: nil, name: value.extracting(0..<0), comparisons: &comparisons)
    }

    /// Checks all of a certificate's names: its subject, unless that's empty, for `directoryName`; the email addresses in it, as those were once written, for
    /// `rfc822Name`; and its subject alternative names.
    ///
    /// - Parameter comparisons: How many names and constraints may still be read, less those read; long ones count more than once.
    /// - Throws: ``CertificateError/nameConstraintViolation`` for a name outside the permitted ones of its kind or inside an excluded one, or once `comparisons`
    ///   run out; ``CertificateError/unsupportedCriticalExtension`` for a name of a kind that's constrained and not compared here: `otherName`, `x400Address`,
    ///   `ediPartyName`, and `registeredID`; ``CertificateError/malformed`` for malformed names.
    func check(_ certificate: borrowing X509Certificate, comparisons: inout Int) throws(CertificateError) {
        try check(subject: certificate.subject, comparisons: &comparisons)
        if let names = certificate.extension(.subjectAlternativeName) { try check(names: names.value, comparisons: &comparisons) }
    }

    /// Checks a certificate's subject.
    package func check(subject: borrowing X509Name, comparisons: inout Int) throws(CertificateError) {
        guard !subject.isEmpty else { return }
        try check(.directoryName, subject.der, comparisons: &comparisons)
        var attributes = subject.attributes
        while let attribute = attributes.next() {
            guard ASN1ObjectIdentifier.emailAddress.matches(attribute.typeContents) else { continue }
            let address = attribute.utf8 ?? [] // (That's no address either.)
            try check(.rfc822Name, address.span.bytes, comparisons: &comparisons)
        }
    }

    /// Checks a certificate's subject alternative names (the extension's value).
    package func check(names: RawSpan, comparisons: inout Int) throws(CertificateError) {
        var names = try GeneralNames(names)
        while let item = try names.next() {
            try check(item.tag, item.value, comparisons: &comparisons)
        }
    }

    private func check(_ tag: ASN1Tag, _ name: RawSpan, comparisons: inout Int) throws(CertificateError) {
        comparisons -= 1 + name.byteCount / 64
        guard comparisons >= 0 else { throw .nameConstraintViolation }
        if try violates(tag: tag, name: name, comparisons: &comparisons) { throw .nameConstraintViolation }
    }

    /// Goes through every constraint, comparing the name with those of its kind; with no `tag`, checking their form.
    private func violates(tag: ASN1Tag?, name: RawSpan, comparisons: inout Int) throws(CertificateError) -> Bool {
        var isConstrained = false, isPermitted = false, isExcluded = false
        var isUnsupported = false
        do throws(BytesError) {
            // (A directoryName's is a Name by itself: the tag around it is explicit.)
            if tag == .directoryName { _ = try X509Name(derEncoded: name) }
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
                    // `minimum` is 0, its default, which may be written out (DER leaves it out), and `maximum` is absent (RFC 5280).
                    if subtree.nextASN1Tag == .contextSpecific(0, constructed: false) {
                        let minimum = try subtree.readASN1Contents(.contextSpecific(0, constructed: false))
                        guard minimum.byteCount == 1, minimum.byte(at: 0) == 0 else { throw .invalidValue }
                    }
                    try subtree.expectEnd()
                    let base = subtree.span.extracting(element.contents)
                    guard let tag else {
                        guard element.tag.isGeneralName, Self.isWellFormed(base, element.tag) else { throw .invalidValue }
                        continue
                    }
                    comparisons -= 1 // Passed, if not compared: a list of any type of name can be long.
                    guard comparisons >= 0 else { throw .limitExceeded }
                    guard Self.isKind(tag, name, constrainedBy: element.tag, base) else { continue }
                    comparisons -= (name.byteCount + base.byteCount) / 64 // And so can each be.
                    guard comparisons >= 0 else { throw .limitExceeded }
                    guard let position = Self.position(of: name, tag, in: base, element.tag, comparisons: &comparisons) else {
                        isUnsupported = true
                        continue
                    }
                    guard comparisons >= 0 else { throw .limitExceeded }
                    if number == 0 {
                        isConstrained = true
                        if position.isPermitted { isPermitted = true }
                    } else if position.isExcluded {
                        isExcluded = true
                    }
                }
            }
            try lists.expectEnd()
        } catch {
            throw error == .limitExceeded ? .nameConstraintViolation : .malformed
        }
        // A DNS name that can't be compared is outside any constraint on names, and inside any exclusion.
        if tag == .dnsName, !DNSName.isWellFormed(name) { return true }
        if isExcluded || (isConstrained && !isPermitted) { return true }
        if isUnsupported { throw .unsupportedCriticalExtension }
        return false
    }

    /// Whether `base` is what a constraint on names of this kind has. (Of an email address's or a URI's that can't be read, only such names are refused.)
    private static func isWellFormed(_ base: RawSpan, _ tag: ASN1Tag) -> Bool {
        switch tag {
        case .dnsName: base.byteCount == 0 || DNSName.isWellFormed(withoutFirstDot(base)) && !base.containsByte(where: { $0.matching(UInt8(ascii: "*")) })
        case .ipAddress: isAddressRange(base)
        case .directoryName: (try? X509Name(derEncoded: base)) != nil
        default: true
        }
    }

    /// Whether a constraint is on names of `name`'s kind: that of its tag; of an `otherName` also of its type, and the one that's an email address with a local
    /// part in UTF-8 (RFC 9598) is as constrained as the others.
    private static func isKind(_ tag: ASN1Tag, _ name: RawSpan, constrainedBy baseTag: ASN1Tag, _ base: RawSpan) -> Bool {
        guard tag == .otherName else { return tag == baseTag }
        var reader = AlignedBytesReader(name), baseReader = AlignedBytesReader(base)
        // (One that can't be read may be of any type.)
        guard let type = try? reader.readASN1Contents(.objectIdentifier) else { return baseTag == .otherName || baseTag == .rfc822Name }
        guard baseTag == .otherName else { return baseTag == .rfc822Name && ASN1ObjectIdentifier.smtpUTF8Mailbox.matches(type) }
        guard let baseType = try? baseReader.readASN1Contents(.objectIdentifier) else { return true }
        return type.bytesEqual(baseType)
    }

    /// Whether `name` is permitted by a constraint of its kind, and whether it's excluded by one; nil for a kind that isn't compared.
    private static func position(
        of name: RawSpan, _ tag: ASN1Tag, in base: RawSpan, _ baseTag: ASN1Tag, comparisons: inout Int
    ) -> (isPermitted: Bool, isExcluded: Bool)? {
        let unreadable = (isPermitted: false, isExcluded: true)
        switch tag {
        case .dnsName: return (DNSName.isWithin(name, base), DNSName.mayBeWithin(name, base))
        case .ipAddress:
            let isInside = contains(base, address: name)
            return (isInside, isInside)
        case .directoryName:
            guard let name = try? X509Name(derEncoded: name), let base = try? X509Name(derEncoded: base) else { return unreadable }
            let containment = name.containment(in: base, work: &comparisons)
            return (containment == .inside, containment != .outside)
        case .rfc822Name:
            guard let mailbox = mailbox(name) else { return unreadable }
            guard let at = base.lastByteOffset(of: UInt8(ascii: "@"), in: 0..<base.byteCount) else { return position(ofHost: mailbox.host, in: base) }
            guard let wanted = Self.mailbox(base) else { return unreadable }
            // RFC 5280, 7.5: only the host is without case.
            let isSame = name.extracting(first: mailbox.at).bytesEqual(base.extracting(first: at)) && mailbox.host.equalsIgnoringASCIICase(wanted.host)
            return (isSame, isSame)
        case .uniformResourceIdentifier:
            guard let host = host(ofURI: name) else { return unreadable }
            return position(ofHost: host, in: base)
        case .otherName where baseTag == .rfc822Name: return unreadable
        default: return nil
        }
    }

    /// Of an email address's or a URI's host: `example.com` is that host alone, `.example.com` those below it.
    private static func position(ofHost host: RawSpan, in base: RawSpan) -> (isPermitted: Bool, isExcluded: Bool) {
        guard DNSName.isWellFormed(withoutFirstDot(base)) else { return (false, true) }
        let isBelow = base.byte(at: 0) == UInt8(ascii: ".")
        let isInside = isBelow ? host.byteCount > base.byteCount && host.hasSuffixIgnoringASCIICase(base) : host.equalsIgnoringASCIICase(base)
        return (isInside, isInside)
    }

    private static func withoutFirstDot(_ base: RawSpan) -> RawSpan {
        base.byteCount > 0 && base.byte(at: 0) == UInt8(ascii: ".") ? base.extracting(droppingFirst: 1) : base
    }

    /// Where an email address's `@` is, and its host; nil if it isn't one.
    @_lifetime(copy address)
    private static func mailbox(_ address: RawSpan) -> Mailbox? {
        guard let at = address.lastByteOffset(of: UInt8(ascii: "@"), in: 0..<address.byteCount), at > 0 else { return nil }
        let host = address.extracting(droppingFirst: at + 1)
        guard HostIdentity.isHostName(host), !address.containsByte(where: { $0.matching(0) }) else { return nil }
        return Mailbox(at: at, host: host)
    }

    private struct Mailbox: ~Escapable {
        let at: Int, host: RawSpan

        @_lifetime(copy host)
        init(at: Int, host: RawSpan) { (self.at, self.host) = (at, host) }
    }

    /// The host in a URI's authority (RFC 3986, 3.2), without the user and the port; nil if there's none, or it's an address, or not a name that can be compared:
    /// RFC 5280 has such a URI refused where there's a constraint.
    @_lifetime(copy uri)
    private static func host(ofURI uri: RawSpan) -> RawSpan? {
        guard let colon = uri.firstByteOffset(where: { $0.matching(UInt8(ascii: ":")) }), uri.extracting(droppingFirst: colon + 1).hasPrefix("//" as Byte2) else { return nil }
        var authority = uri.extracting(droppingFirst: colon + 3)
        for index in 0..<authority.byteCount {
            let byte = authority.byte(at: index)
            if byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#") {
                authority = authority.extracting(first: index)
                break
            }
            // No URI has these, and where a host ends that has a `\` after it browsers and others don't agree.
            guard byte > 0x20, byte < 0x7F, byte != UInt8(ascii: "\\") else { return nil }
        }
        if let at = authority.lastByteOffset(of: UInt8(ascii: "@"), in: 0..<authority.byteCount) { authority = authority.extracting(droppingFirst: at + 1) }
        if let port = authority.firstByteOffset(where: { $0.matching(UInt8(ascii: ":")) }) {
            // (Only digits: with a second colon it may be read in two ways.)
            for index in (port + 1)..<authority.byteCount where !authority.byte(at: index).isASCIIDigit { return nil }
            authority = authority.extracting(first: port)
        }
        return HostIdentity.isHostName(authority) ? authority : nil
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
