public import Bytes

/// A certificate revocation list, v1 or v2 (RFC 5280, 5), parsed in place: its fields are views of the DER it came from, and
/// parsing allocates nothing and doesn't look at the entries, of which there can be a million.
///
/// ```swift
/// for der in try X509RevocationList.decodePEM(pemText) {
///     let list = try X509RevocationList(derEncoded: der.span.bytes)
///     guard list.issuer.der.bytesEqual(certificate.issuer.der), list.isSigned(by: issuer) else { continue }
///     if try list.lookUp(certificate).isRevoked { … }
/// }
/// ```
///
/// That alone isn't a check of a certificate: the list must be in force (``thisUpdate``, ``nextUpdate``), its issuer allowed to
/// sign lists, and its extensions, which can limit it to some certificates, understood. BytesTLS's `CertificateVerifier` does all
/// of it for a chain, given `RevocationLists`.
///
/// The list is `~Escapable`: it borrows the DER. Strict DER, as ``X509Certificate`` has it.
public struct X509RevocationList: ~Escapable {
    /// The list's DER encoding, exactly.
    public let der: RawSpan
    /// The issuer's `Name` element.
    private let issuerName: RawSpan
    /// When the list was issued.
    public let thisUpdate: X509Time
    /// When a newer one will have been issued, or nil if the list doesn't say.
    public let nextUpdate: X509Time?
    /// The `TBSCertList` element, tag and length included: the bytes the issuer signed.
    private let signedPart: RawSpan
    private let algorithm: X509Algorithm
    private let signature: RawSpan
    /// The contents of the sequence of entries: empty if there are none.
    private let entries: RawSpan
    /// The extension list's contents.
    private let extensionList: RawSpan?

    /// Parses the DER encoding of one revocation list. Its entries are only looked at by ``lookUp(_:)``.
    ///
    /// - Parameter der: The list's bytes, and nothing after them.
    /// - Throws: ``BytesError/insufficientData`` if it's cut short; ``BytesError/trailingData`` if bytes follow it;
    ///   ``BytesError/mismatch`` if an element has the wrong tag; ``BytesError/invalidValue`` for any other violation
    ///   of DER or RFC 5280's structure (differing inner and outer algorithms, a repeated extension, or extensions in a v1 list).
    @_lifetime(copy der)
    public init(derEncoded der: RawSpan) throws(BytesError) {
        self.der = der
        var outer = AlignedBytesReader(der)
        var fields = try outer.readASN1(.sequence)
        try outer.expectEnd()
        // CertificateList ::= SEQUENCE { tbsCertList, signatureAlgorithm, signatureValue }.
        var start = fields.position
        var list = try fields.readASN1(.sequence)
        signedPart = fields.bytes(since: start)
        start = fields.position
        algorithm = try X509Layout.algorithm(&fields)
        let outerAlgorithm = fields.bytes(since: start)
        signature = try X509Layout.readBitString(&fields, .bitString, allowingUnusedBits: false)
        try fields.expectEnd()

        // version INTEGER OPTIONAL: v2 if it's there.
        var isVersion2 = false
        if list.nextASN1Tag == .integer {
            guard try list.readASN1SmallInteger() == 1 else { throw .invalidValue }
            isVersion2 = true
        }
        start = list.position
        _ = try list.readASN1Element(.sequence)
        guard list.bytes(since: start).bytesEqual(outerAlgorithm) else { throw .invalidValue }
        start = list.position
        var failure: LocatedBytesError? // (Where in the name or extensions: not reported.)
        var name = try list.readASN1(.sequence)
        try X509Layout.checkName(&name, in: der, failure: &failure)
        issuerName = list.bytes(since: start)
        thisUpdate = try X509Layout.readTime(&list)
        nextUpdate = list.nextASN1Tag == .utcTime || list.nextASN1Tag == .generalizedTime ? try X509Layout.readTime(&list) : nil
        entries = list.nextASN1Tag == .sequence ? try list.readASN1Contents(.sequence) : der.extracting(0..<0)
        let extensionsTag = ASN1Tag.contextSpecific(0, constructed: true)
        if list.nextASN1Tag == extensionsTag {
            guard isVersion2 else { throw .invalidValue }
            var wrapper = try list.readASN1(extensionsTag)
            var items = try wrapper.readASN1(.sequence)
            try wrapper.expectEnd()
            guard !items.isAtEnd else { throw .invalidValue } // SIZE (1..MAX).
            extensionList = items.span
            // (A list has none of those this decodes. It checks the rest, and that none is there twice.)
            var constraints: X509BasicConstraints?, usage: X509KeyUsage?
            _ = try X509Layout.parseExtensions(&items, in: der, failure: &failure, basicConstraints: &constraints, keyUsage: &usage)
        } else {
            extensionList = nil
        }
        try list.expectEnd()
    }

    /// The distinguished name of the authority that issued the list.
    public var issuer: X509Name {
        @_lifetime(copy self) get { X509Name(der: issuerName) }
    }

    /// The signature algorithm, such as `ASN1ObjectIdentifier.ecdsaWithSHA256`.
    public var signatureAlgorithm: ASN1ObjectIdentifier { ASN1ObjectIdentifier(validated: algorithm.identifier) }

    /// Every extension of the list itself (entries have their own), in order: iterate with `next()`.
    public var extensions: X509Extensions {
        @_lifetime(copy self) get {
            guard let extensionList else { return X509Extensions(der.extracting(0..<0)) }
            return X509Extensions(extensionList)
        }
    }

    /// The extension with identifier `identifier`, or nil.
    ///
    /// - Parameter identifier: The extension's identifier.
    /// - Returns: The extension.
    @_lifetime(copy self)
    public func `extension`(_ identifier: ASN1ObjectIdentifier) -> X509Extension? {
        var all = extensions
        while let item = all.next() {
            if identifier.matches(item.identifierContents) { return item }
        }
        return nil
    }

    /// Whether the list's signature verifies with `issuer`'s public key, by the algorithms ``X509Certificate/isSigned(by:)`` takes.
    /// This hashes the whole list.
    ///
    /// - Parameter issuer: The certificate whose key should have signed the list.
    /// - Returns: `true` if the signature is valid; `false` for an invalid signature, an unsupported algorithm or key, or a key
    ///   that doesn't match the algorithm.
    public func isSigned(by issuer: borrowing X509Certificate) -> Bool {
        X509Certificate.isValidSignature(signature, algorithm, for: signedPart, by: issuer)
    }
}

// MARK: - Entries

public extension X509RevocationList {
    /// What a list says of a certificate.
    struct Finding: Hashable, Sendable {
        /// Whether the certificate is revoked. (An entry saying that it no longer is, `removeFromCRL`, isn't one.)
        public var isRevoked = false
        /// Whether some entry, the certificate's or another, has a critical extension. None is known here, and it may change what
        /// the entries mean, so such a list says nothing for certain.
        public var hasUnknownCriticalExtension = false
    }

    /// Looks for `certificate`'s serial number among the entries: that `certificate` has the list's issuer is the caller's to check.
    ///
    /// One pass over all the entries, without allocating. Nothing is kept: a list is asked about a certificate or two.
    /// Revocation dates aren't read, only their form is checked.
    ///
    /// - Parameter certificate: A certificate the list's issuer issued.
    /// - Returns: What was found.
    /// - Throws: ``BytesError`` if an entry, whether it's the certificate's or not, isn't DER of RFC 5280's structure, or names another
    ///   issuer (an indirect list's do).
    func lookUp(_ certificate: borrowing X509Certificate) throws(BytesError) -> Finding {
        try Self.search(entries, for: certificate.serialNumber)
    }
}

extension X509RevocationList {
    /// `SEQUENCE { SEQUENCE { reasonCode, OCTET STRING { ENUMERATED` up to the reason: the extensions nearly every entry has that
    /// has any.
    private static var reasonPrefix: Byte13 {
        [0x30, 0x0C, 0x30, 0x0A, 0x06, 0x03, 0x55, 0x1D, 0x15, 0x04, 0x03, 0x0A, 0x01]
    }

    /// The reason that takes an entry back (`removeFromCRL`).
    private static var removal: Int { 8 }

    /// `RevokedCertificates ::= SEQUENCE OF SEQUENCE { userCertificate INTEGER, revocationDate Time, crlEntryExtensions Extensions
    /// OPTIONAL }`, given its contents.
    static func search(_ entries: RawSpan, for serialNumber: RawSpan) throws(BytesError) -> Finding {
        var finding = Finding()
        let end = entries.byteCount
        var offset = 0
        while offset < end {
            let entry = try ASN1Element.parseHeader(entries, at: offset)
            guard entry.tag == .sequence else { throw .mismatch }
            let entryEnd = entry.range.upperBound
            let number = try ASN1Element.parseHeader(entries, at: entry.contents.lowerBound)
            guard number.tag == .integer else { throw .mismatch }
            let time = try ASN1Element.parseHeader(entries, at: number.range.upperBound)
            guard time.tag == .utcTime && time.contents.count == 13 || time.tag == .generalizedTime && time.contents.count == 15,
                  time.range.upperBound <= entryEnd else { throw .invalidValue }
            let digits = entries.extracting(number.contents)
            try X509Layout.checkInteger(digits)
            // (Most differ in the last byte.)
            let isNamed = digits.byteCount == serialNumber.byteCount
                && digits.byte(at: digits.byteCount &- 1) == serialNumber.byte(at: digits.byteCount &- 1) && digits.bytesEqual(serialNumber)
            var reason = 0
            if time.range.upperBound < entryEnd {
                let rest = entries.extracting(time.range.upperBound..<entryEnd)
                if rest.byteCount == 14, rest.hasPrefix(reasonPrefix) {
                    reason = Int(rest.byte(at: 13))
                } else {
                    reason = try readExtensions(rest, &finding)
                }
            }
            if isNamed, reason != removal { finding.isRevoked = true }
            offset = entryEnd
        }
        return finding
    }

    /// Checks an entry's extensions.
    ///
    /// - Returns: The reason given for the revocation, or 0.
    @inline(never)
    private static func readExtensions(_ element: RawSpan, _ finding: inout Finding) throws(BytesError) -> Int {
        var outer = AlignedBytesReader(element), reason = 0
        var items = try outer.readASN1(.sequence), hasReason = false
        try outer.expectEnd()
        while !items.isAtEnd {
            let item = try X509Layout.extensionParts(items.readASN1Contents(.sequence))
            if item.isCritical { finding.hasUnknownCriticalExtension = true }
            if ASN1ObjectIdentifier.reasonCode.matches(item.identifierContents) {
                // (Of two reasons the second could take back the revocation.)
                guard !hasReason else { throw .invalidValue }
                hasReason = true
                var value = AlignedBytesReader(item.value)
                reason = try X509Layout.smallInteger(value.readASN1Contents(.enumerated))
                try value.expectEnd()
            } else if ASN1ObjectIdentifier.certificateIssuer.matches(item.identifierContents) {
                throw .invalidValue
            }
        }
        return reason
    }
}

// MARK: - What a list is about

/// A set of reasons for revocation (`ReasonFlags`), as OpenSSL numbers them: bit n is the bit string's byte n / 8, from its low bit.
package struct X509RevocationReasons: OptionSet, Sendable {
    package var rawValue: UInt16
    package init(rawValue: UInt16) { self.rawValue = rawValue }

    /// Every reason there is.
    package static var all: Self { Self(rawValue: 0x807F) }

    /// The reasons in a bit string's bytes.
    init(_ bits: RawSpan) {
        rawValue = UInt16(truncatingIfNeeded: bits.integer(at: 0, byteCount: min(bits.byteCount, 2), .littleEndian)) & Self.all.rawValue
    }
}

/// `DistributionPointName`: where a list is found, in a certificate and in the list itself, which ties one to the other.
package struct X509DistributionPointName: ~Escapable {
    /// The names' `GeneralNames` contents, or those of one relative name.
    package let contents: RawSpan
    /// Whether it's a name relative to the list's issuer.
    package let isRelative: Bool

    /// Reads one, in the `[0]` that both structures give it.
    @_lifetime(copy reader)
    init(_ reader: inout AlignedBytesReader) throws(BytesError) {
        var wrapper = try reader.readASN1(.contextSpecific(0, constructed: true))
        isRelative = wrapper.nextASN1Tag == .contextSpecific(1, constructed: true)
        contents = try wrapper.readASN1Contents(.contextSpecific(isRelative ? 1 : 0, constructed: true))
        try wrapper.expectEnd()
        try X509Layout.checkStructure(contents, depth: 1)
    }
}

/// The issuing distribution point extension (RFC 5280, 5.2.5): which certificates a list is about.
package struct X509IssuingDistributionPoint: ~Escapable {
    package let name: X509DistributionPointName?
    package let hasOnlyServerCertificates: Bool
    package let hasOnlyAuthorityCertificates: Bool
    package let hasOnlyAttributeCertificates: Bool
    /// Whether it leaves some reasons to other lists.
    package let hasOnlySomeReasons: Bool
    /// Whether its entries may be other issuers' certificates.
    package let isIndirect: Bool

    /// Parses the extension's value.
    @_lifetime(copy value)
    package init(_ value: RawSpan) throws(BytesError) {
        var outer = AlignedBytesReader(value)
        var fields = try outer.readASN1(.sequence)
        try outer.expectEnd()
        /// `[number] BOOLEAN DEFAULT FALSE`.
        func flag(_ number: UInt8, _ fields: inout AlignedBytesReader) throws(BytesError) -> Bool {
            let tag = ASN1Tag.contextSpecific(number, constructed: false)
            guard fields.nextASN1Tag == tag else { return false }
            guard try X509Layout.boolean(fields.readASN1Contents(tag)) else { throw .invalidValue }
            return true
        }
        name = fields.nextASN1Tag == .contextSpecific(0, constructed: true) ? try X509DistributionPointName(&fields) : nil
        hasOnlyServerCertificates = try flag(1, &fields)
        hasOnlyAuthorityCertificates = try flag(2, &fields)
        let reasons = ASN1Tag.contextSpecific(3, constructed: false)
        hasOnlySomeReasons = fields.nextASN1Tag == reasons
        if hasOnlySomeReasons { _ = try X509Layout.readBitString(&fields, reasons, allowingUnusedBits: true) }
        isIndirect = try flag(4, &fields)
        hasOnlyAttributeCertificates = try flag(5, &fields)
        try fields.expectEnd()
    }
}

/// One of a certificate's CRL distribution points (RFC 5280, 4.2.1.13).
package struct X509DistributionPoint: ~Escapable {
    package let name: X509DistributionPointName?
    /// The reasons the lists there cover.
    package let reasons: X509RevocationReasons
    /// The `GeneralNames` contents of the lists' issuer, if it isn't the certificate's.
    package let issuer: RawSpan?

    /// Reads the next of the extension's points.
    @_lifetime(copy points)
    package init(_ points: inout AlignedBytesReader) throws(BytesError) {
        var fields = try points.readASN1(.sequence)
        name = fields.nextASN1Tag == .contextSpecific(0, constructed: true) ? try X509DistributionPointName(&fields) : nil
        let reasonsTag = ASN1Tag.contextSpecific(1, constructed: false), issuerTag = ASN1Tag.contextSpecific(2, constructed: true)
        reasons = fields.nextASN1Tag == reasonsTag ? try X509RevocationReasons(X509Layout.readBitString(&fields, reasonsTag, allowingUnusedBits: true)) : .all
        issuer = fields.nextASN1Tag == issuerTag ? try fields.readASN1Contents(issuerTag) : nil
        if let issuer { try X509Layout.checkStructure(issuer, depth: 1) }
        try fields.expectEnd()
    }
}

extension ASN1Tag {
    /// `ENUMERATED`.
    static var enumerated: Self { Self(rawValue: 0x0A) }
}

package extension ASN1ObjectIdentifier {
    static var issuerAlternativeName: Self { extensionIdentifier(18) }
    static var deltaCRLIndicator: Self { extensionIdentifier(27) }
    static var issuingDistributionPoint: Self { extensionIdentifier(28) }
    static var cRLDistributionPoints: Self { extensionIdentifier(31) }
    internal static var reasonCode: Self { extensionIdentifier(21) }
    internal static var certificateIssuer: Self { extensionIdentifier(29) }

    /// `id-ce NUMBER`, 2.5.29.NUMBER.
    private static func extensionIdentifier(_ number: UInt8) -> Self { Self(known: [0x55, 0x1D, number]) }
}

// MARK: - PEM

public extension X509RevocationList {
    /// The DER encodings of the revocation lists in PEM text: each `-----BEGIN X509 CRL-----` block, as
    /// ``X509Certificate/decodePEM(_:)-(RawSpan)`` finds certificates.
    ///
    /// - Parameters:
    ///   - text: The PEM text's bytes (ASCII).
    ///   - lists: Gets each list's DER at its end, in order (not parsed).
    /// - Throws: ``BytesError/invalidValue`` for a block whose Base64 is malformed or whose end line is missing or mislabeled: `lists` has those before it.
    static func decodePEM(_ text: RawSpan, into lists: inout [[UInt8]]) throws(BytesError) {
        try PEM.decode(text, label: "X509 CRL", into: &lists)
    }
}
