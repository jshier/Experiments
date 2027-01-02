package import Bytes

// Distinguished names compared and written as OpenSSL does both: for name constraints, and to show them. Neither is for finding an issuer, whose name is the
// same bytes (`X509Name.der`).

package extension X509Name {
    /// The name in `der`, which isn't part of a certificate that was parsed: a `directoryName`, or a name constraint's.
    ///
    /// - Throws: ``BytesError`` for anything but a `Name`, and nothing after it.
    @_lifetime(copy der)
    init(derEncoded der: RawSpan) throws(BytesError) {
        var outer = AlignedBytesReader(der), failure: LocatedBytesError?
        var names = try outer.readASN1(.sequence)
        try outer.expectEnd()
        try X509Layout.checkName(&names, in: der, failure: &failure)
        self.init(der: der)
    }

    /// Whether there's nothing in it, as in the subject of a certificate whose names are all alternative ones.
    var isEmpty: Bool { relativeNames.der.byteCount == 0 }

    /// Where a name is to a subtree of names (RFC 5280, 4.2.1.10).
    enum Containment {
        case inside, outside
        /// Inside, if text that can't be read here is what it would have to be.
        case unknown
    }

    /// Whether the name begins with the relative names of `subtree`, all of them, in their order.
    ///
    /// - Parameter work: What may still be done: each comparison takes one, and one more for each 16 bytes. Below 0 the answer is `unknown`.
    func containment(in subtree: borrowing X509Name, work: inout Int) -> Containment {
        var names = relativeNames, bases = subtree.relativeNames
        var containment = Containment.inside
        while let base = bases.next() {
            guard let name = names.next() else { return .outside }
            switch Self.isSame(names.der.extracting(name.contents), bases.der.extracting(base.contents), work: &work) {
            case true?: break
            case false?: return .outside
            case nil: containment = .unknown
            }
            guard work >= 0 else { return .unknown }
        }
        return containment
    }
}

extension X509Name {
    /// Its relative names, each a set of attributes.
    var relativeNames: X509Elements {
        @_lifetime(copy self) get {
            // (Checked when it was parsed.)
            X509Elements(der.extracting((try? ASN1Element.parseHeader(der, at: 0))?.contents ?? 0..<0))
        }
    }

    /// Whether two relative names have the same attributes, in whatever order; nil if that can't be told.
    private static func isSame(_ a: RawSpan, _ b: RawSpan, work: inout Int) -> Bool? {
        work -= 1 + min(a.byteCount, b.byteCount) / 16
        if a.bytesEqual(b) { return true }
        guard let hasAll = has(a, allOf: b, work: &work) else { return has(b, allOf: a, work: &work) == false ? false : nil }
        guard hasAll, let isSame = has(b, allOf: a, work: &work) else { return hasAll ? nil : false }
        // As many, too (RFC 5280, 7.1). One with an attribute twice isn't what's permitted, nor should that get it around what's excluded.
        return isSame && count(a) != count(b) ? nil : isSame
    }

    private static func count(_ set: RawSpan) -> Int {
        var attributes = X509NameAttributes(set: set), count = 0
        while attributes.next() != nil { count += 1 }
        return count
    }

    private static func has(_ set: RawSpan, allOf others: RawSpan, work: inout Int) -> Bool? {
        var wanted = X509NameAttributes(set: others), isCertain = true
        while let attribute = wanted.next() {
            var candidates = X509NameAttributes(set: set), found: Bool? = false
            while found != true, let candidate = candidates.next() {
                let isEqual = candidate.isEqual(to: attribute, work: &work)
                guard work >= 0 else { return nil }
                if isEqual != false { found = isEqual }
            }
            guard found != false else { return false }
            if found == nil { isCertain = false }
        }
        return isCertain ? true : nil
    }
}

package extension X509NameAttribute {
    /// The value as UTF-8, if it's text of a type names use, `VisibleString` and `NumericString` too: nil as ``string`` is otherwise.
    var utf8: [UInt8]? {
        switch valueTag {
        case .utf8String, .printableString, .ia5String, .visibleString, .numericString:
            let limit: UInt8 = valueTag == .utf8String ? 0xFF : 0x7F
            for index in 0..<value.byteCount where value.byte(at: index) > limit { return nil }
            guard valueTag != .utf8String || (try? UTF8Span(validating: Span(viewing: value))) != nil else { return nil }
            return [UInt8](copying: value)
        default:
            return string.map { Array($0.utf8) }
        }
    }
}

extension X509NameAttribute {
    /// Whether two attributes are the same to OpenSSL: the same type, and the same text, whatever string types it's in, without regard to ASCII case, blanks
    /// around it, and how many there are between words (RFC 5280, 7.1, less Unicode's normalization and case). Nil if one of them isn't text, or malformed: then
    /// only the same bytes are the same.
    func isEqual(to other: borrowing X509NameAttribute, work: inout Int) -> Bool? {
        work -= 1
        guard typeContents.bytesEqual(other.typeContents) else { return false }
        if valueTag == other.valueTag, value.bytesEqual(other.value) { return true }
        work -= (value.byteCount + other.value.byteCount) / 16
        guard work >= 0, let text = utf8, let otherText = other.utf8 else { return nil }
        return Self.folded(text) == Self.folded(otherText)
    }

    private static func folded(_ text: [UInt8]) -> [UInt8] {
        var folded: [UInt8] = []
        folded.reserveCapacity(text.count)
        var isBlankPending = false
        for byte in text {
            guard !byte.isASCIIWhitespace else {
                isBlankPending = !folded.isEmpty
                continue
            }
            if isBlankPending { folded.append(0x20) }
            isBlankPending = false
            folded.append(byte.asciiLowercased)
        }
        return folded
    }
}

extension X509NameAttributes {
    /// The attributes of one relative name, given its set's contents.
    @_lifetime(copy set)
    init(set: RawSpan) {
        der = set
        names = X509Elements(set.extracting(0..<0))
        attributes = X509Elements(set)
    }
}

// MARK: - Shown

public extension X509Name {
    /// The two ways OpenSSL's users write a name on one line.
    enum TextForm: Sendable {
        /// `C=US; O="Test, Org"; CN=Bücher`: what curl's `-v` says of a server's certificate.
        case semicolons
        /// `C = US, O = "Test, Org", CN = B\C3\BCcher`: `openssl x509 -nameopt oneline`'s, and curl's in `%{certs}`.
        case commas
    }

    /// The name on one line, as OpenSSL writes it: attributes by their short names, or their numbers; several in one relative name with `+` between them; values
    /// in quotes where they have a separator in them, or blanks at their ends, and what isn't printable as `\` and two digits. A value that isn't text is `#` and
    /// its DER in hexadecimal digits.
    func text(_ form: TextForm) -> String {
        var line: [UInt8] = [], sets = relativeNames
        while let set = sets.next() {
            if !line.isEmpty { line += form == .semicolons ? "; ".utf8 : ", ".utf8 }
            var attributes = X509NameAttributes(set: sets.der.extracting(set.contents)), isFirst = true
            while let attribute = attributes.next() {
                if !isFirst { line += " + ".utf8 }
                isFirst = false
                line += (attribute.type.attributeShortName ?? attribute.type.description).utf8
                line += form == .semicolons ? "=".utf8 : " = ".utf8
                attribute.appendText(to: &line, escapesNonASCII: form == .commas)
            }
        }
        return String(decoding: line, as: UTF8.self)
    }
}

private extension X509NameAttribute {
    /// Appends the value as OpenSSL's `ASN1_STRING_print_ex` writes it with `XN_FLAG_ONELINE`'s flags.
    func appendText(to line: inout [UInt8], escapesNonASCII: Bool) {
        // (UTF-8 that isn't valid is escaped or passed on as it is, which the line's own decoding sees to.)
        guard let text = valueTag == .utf8String ? [UInt8](copying: value) : utf8 else {
            line.append(UInt8(ascii: "#"))
            var element = [valueTag.rawValue]
            element.append(UInt64(value.byteCount), as: .der)
            element.append(copying: value)
            return line.append(asciiHexadecimalOf: element.span.bytes, uppercase: true)
        }
        let start = line.count
        var isQuoted = false
        for (index, byte) in text.enumerated() {
            switch byte {
            case UInt8(ascii: "+"), UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: "<"), UInt8(ascii: ">"):
                isQuoted = true
                line.append(byte)
            case UInt8(ascii: " ") where index == 0 || index == text.count - 1, UInt8(ascii: "#") where index == 0 && text.count > 1:
                isQuoted = true
                line.append(byte)
            case UInt8(ascii: "\""), UInt8(ascii: "\\"):
                line += [UInt8(ascii: "\\"), byte]
            case _ where byte < 0x20 || byte == 0x7F || byte >= 0x80 && escapesNonASCII:
                line.append(UInt8(ascii: "\\"))
                line.append(asciiHexadecimal: UInt(byte), minimumWidth: 2, uppercase: true)
            default:
                line.append(byte)
            }
        }
        guard isQuoted else { return }
        line.insert(UInt8(ascii: "\""), at: start)
        line.append(UInt8(ascii: "\""))
    }
}

public extension ASN1ObjectIdentifier {
    /// OpenSSL's short name for an attribute of a name, such as `CN`; nil for one that names seldom have.
    var attributeShortName: String? {
        switch description {
        case "2.5.4.3": "CN"
        case "2.5.4.4": "SN"
        case "2.5.4.5": "serialNumber"
        case "2.5.4.6": "C"
        case "2.5.4.7": "L"
        case "2.5.4.8": "ST"
        case "2.5.4.9": "street"
        case "2.5.4.10": "O"
        case "2.5.4.11": "OU"
        case "2.5.4.12": "title"
        case "2.5.4.13": "description"
        case "2.5.4.15": "businessCategory"
        case "2.5.4.16": "postalAddress"
        case "2.5.4.17": "postalCode"
        case "2.5.4.18": "postOfficeBox"
        case "2.5.4.19": "physicalDeliveryOfficeName"
        case "2.5.4.20": "telephoneNumber"
        case "2.5.4.41": "name"
        case "2.5.4.42": "GN"
        case "2.5.4.43": "initials"
        case "2.5.4.44": "generationQualifier"
        case "2.5.4.45": "x500UniqueIdentifier"
        case "2.5.4.46": "dnQualifier"
        case "2.5.4.51": "houseIdentifier"
        case "2.5.4.65": "pseudonym"
        case "2.5.4.72": "role"
        case "2.5.4.97": "organizationIdentifier"
        case "1.2.840.113549.1.9.1": "emailAddress"
        case "1.2.840.113549.1.9.2": "unstructuredName"
        case "1.2.840.113549.1.9.8": "unstructuredAddress"
        case "0.9.2342.19200300.100.1.1": "UID"
        case "0.9.2342.19200300.100.1.3": "mail"
        case "0.9.2342.19200300.100.1.25": "DC"
        case "1.3.6.1.4.1.311.60.2.1.1": "jurisdictionL"
        case "1.3.6.1.4.1.311.60.2.1.2": "jurisdictionST"
        case "1.3.6.1.4.1.311.60.2.1.3": "jurisdictionC"
        default: nil
        }
    }

    /// OpenSSL's name for the algorithm of a key or a signature in a certificate, such as `ecdsa-with-SHA256`; nil for one that isn't here.
    var algorithmName: String? {
        switch description {
        case "1.2.840.113549.1.1.1": "rsaEncryption"
        case "1.2.840.113549.1.1.4": "md5WithRSAEncryption"
        case "1.2.840.113549.1.1.5": "sha1WithRSAEncryption"
        case "1.2.840.113549.1.1.10": "rsassaPss"
        case "1.2.840.113549.1.1.11": "sha256WithRSAEncryption"
        case "1.2.840.113549.1.1.12": "sha384WithRSAEncryption"
        case "1.2.840.113549.1.1.13": "sha512WithRSAEncryption"
        case "1.2.840.113549.1.1.14": "sha224WithRSAEncryption"
        case "1.2.840.10045.2.1": "id-ecPublicKey"
        case "1.2.840.10045.4.1": "ecdsa-with-SHA1"
        case "1.2.840.10045.4.3.1": "ecdsa-with-SHA224"
        case "1.2.840.10045.4.3.2": "ecdsa-with-SHA256"
        case "1.2.840.10045.4.3.3": "ecdsa-with-SHA384"
        case "1.2.840.10045.4.3.4": "ecdsa-with-SHA512"
        case "1.2.840.10045.3.1.7": "prime256v1"
        case "1.3.132.0.34": "secp384r1"
        case "1.3.132.0.35": "secp521r1"
        case "1.3.101.112": "ED25519"
        case "1.3.101.113": "ED448"
        default: nil
        }
    }
}

public extension X509Certificate {
    /// The size of its public key as OpenSSL counts it: the bits of an RSA modulus, or of a curve's order; nil for a key of another kind, or a malformed one.
    var publicKeyBitCount: Int? {
        switch publicKeyAlgorithm {
        case .rsaEncryption, .rsassaPSS:
            var outer = AlignedBytesReader(publicKey)
            guard var key = try? outer.readASN1(.sequence), let modulus = try? key.readASN1UnsignedInteger(), modulus.byteCount > 0 else { return nil }
            return 8 * modulus.byteCount - modulus.byte(at: 0).leadingZeroBitCount
        case .ecPublicKey:
            return switch namedCurve {
            case .prime256v1: 256
            case .secp384r1: 384
            case .secp521r1: 521
            default: nil
            }
        case .ed25519: return 256
        default: return nil
        }
    }
}

public extension X509Time {
    /// The time as OpenSSL writes it: `Jan  2 03:30:12 2027 GMT`.
    var text: String {
        func padded(_ value: Int, with pad: String = "0") -> String { value < 10 ? pad + String(value) : String(value) }
        let months: StaticString = "JanFebMarAprMayJunJulAugSepOctNovDec"
        let name = months.bytes.extracting((3 * (month - 1))..<(3 * month))
        return String(decoding: [UInt8](copying: name), as: UTF8.self)
            + " \(padded(day, with: " ")) \(padded(hour)):\(padded(minute)):\(padded(second)) \(year) GMT"
    }
}
