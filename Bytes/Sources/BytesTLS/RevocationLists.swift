internal import Bytes
internal import BytesCrypto

/// Certificate revocation lists to check chains by (``CertificateVerifier/revocationLists``): what curl's `--crlfile` holds.
///
/// ```swift
/// var verifier = CertificateVerifier(trustStore: store)
/// verifier.revocationLists = try RevocationLists(pem: text)
/// ```
///
/// A list is kept as it is, decoded from PEM, whatever its size: its entries are neither counted nor indexed, but passed over once
/// for each certificate it's asked about.
public struct RevocationLists: Sendable {
    /// One list's DER, and what says whether it's of use for a certificate.
    private struct Entry {
        var der: [UInt8]
        var issuerHash: UInt64
    }

    private var entries: [Entry] = []

    /// No lists: every chain checked by them is refused, but for a certificate trusted by itself.
    public init() {}

    /// The lists of a PEM file.
    ///
    /// - Parameter text: The text's bytes, as ``add(pem:)`` takes them.
    /// - Throws: What ``add(pem:)`` throws.
    public init(pem text: RawSpan) throws(CertificateError) {
        guard try add(pem: text) > 0 else { throw .malformedRevocationList }
    }

    /// Lists given as DER, one array each.
    ///
    /// - Parameter lists: The lists' DER.
    /// - Throws: ``CertificateError/malformedRevocationList`` if one doesn't parse.
    public init(der lists: [[UInt8]]) throws(CertificateError) { try add(der: lists) }

    /// How many lists there are.
    public var count: Int { entries.count }

    /// Adds the lists of PEM text: every `X509 CRL` block. Blocks with other labels are skipped.
    ///
    /// - Parameter text: The text's bytes.
    /// - Returns: How many lists there were.
    /// - Throws: ``CertificateError/malformedRevocationList`` if a block has no end line, or one doesn't parse (its entries aren't looked
    ///   at). The lists before that one are added: what they revoke stays revoked.
    @discardableResult
    public mutating func add(pem text: RawSpan) throws(CertificateError) -> Int {
        var lists: [[UInt8]] = [], isWhole = true
        do throws(BytesError) { try X509RevocationList.decodePEM(text, into: &lists) } catch { isWhole = false }
        try add(der: lists)
        guard isWhole else { throw .malformedRevocationList }
        return lists.count
    }

    /// Adds lists given as DER, one array each.
    ///
    /// - Parameter lists: The lists' DER.
    /// - Throws: ``CertificateError/malformedRevocationList`` if one doesn't parse. The lists before that one are added.
    public mutating func add(der lists: [[UInt8]]) throws(CertificateError) {
        for list in lists {
            do throws(BytesError) {
                let parsed = try X509RevocationList(derEncoded: list.span.bytes)
                // (Read when it's asked about otherwise, and then it would be passed over: a file that's no good is better told of now.)
                if let point = parsed.extension(.issuingDistributionPoint) { _ = try X509IssuingDistributionPoint(point.value) }
                entries.append(Entry(der: list, issuerHash: TrustStore.hash(parsed.issuer.der)))
            } catch {
                throw .malformedRevocationList
            }
        }
    }
}

// MARK: - Checking

/// The certificates of a path, the server's first and a self-signed one last: their DER.
struct CertificatePath {
    var certificates: [[UInt8]]
}

extension RevocationLists {
    /// How well a list serves for a certificate. (OpenSSL's marks, whose sums it compares.)
    private struct Suitability: OptionSet {
        var rawValue: Int
        static var isUnderstood: Self { Self(rawValue: 0x100) }
        static var isInScope: Self { Self(rawValue: 0x80) }
        static var isInForce: Self { Self(rawValue: 0x40) }
        /// Whether its issuer is the certificate's own, and not one of the same name further on.
        static var isIssuers: Self { Self(rawValue: 0x10) }
    }

    /// The list chosen for a certificate.
    private struct Choice {
        var index: Int
        var suitability: Suitability
        /// Which certificate of the path issued it.
        var issuer: Int
        /// The reasons it and those before it cover.
        var reasons: X509RevocationReasons
        var issued: X509Time
    }

    /// Why a certificate of `path` is refused, or can't be accepted for want of a list; nil if none is.
    ///
    /// As OpenSSL does it with `X509_V_FLAG_CRL_CHECK_ALL`: every certificate but the root needs a list that its issuer
    /// signed, in force, about certificates of its kind, and without its number.
    func problem(in path: CertificatePath, at time: Int64) -> CertificateError? {
        for position in path.certificates.indices.dropLast() {
            let der = path.certificates[position]
            guard let certificate = try? X509Certificate(derEncoded: der.span.bytes) else { return .malformed }
            if let problem = problem(with: certificate, at: position, in: path, time) { return problem }
        }
        return nil
    }

    private func problem(with certificate: borrowing X509Certificate, at position: Int, in path: CertificatePath, _ time: Int64) -> CertificateError? {
        // A certificate may say that each of several lists covers some reasons: all must be covered.
        var reasons: X509RevocationReasons = []
        while reasons != .all {
            let choice: Choice
            do throws(CertificateError) {
                guard let best = try choose(for: certificate, at: position, in: path, covered: reasons, time) else { return .unableToGetRevocationList }
                choice = best
            } catch { return error }
            let listDER = entries[choice.index].der, issuerDER = path.certificates[choice.issuer]
            guard let list = try? X509RevocationList(derEncoded: listDER.span.bytes),
                  let issuer = try? X509Certificate(derEncoded: issuerDER.span.bytes) else { return .malformedRevocationList }

            if let usage = issuer.keyUsage, !usage.contains(.cRLSign) { return .notRevocationListSigner }
            guard choice.suitability.contains(.isInScope) else { return .differentRevocationListScope }
            if let problem = list.validityProblem(at: time) { return problem }
            // Before the entries: nobody else's are looked at.
            guard list.isSigned(by: issuer) else { return .revocationListSignatureFailure }
            guard let finding = try? list.lookUp(certificate) else { return .malformedRevocationList }
            if !choice.suitability.contains(.isUnderstood) || finding.hasUnknownCriticalExtension { return .unsupportedCriticalRevocationListExtension }
            if finding.isRevoked { return .revoked }
            reasons = choice.reasons
        }
        return nil
    }

    /// The best list for `certificate` of those that cover reasons `covered` doesn't, the newest of equals.
    private func choose(
        for certificate: borrowing X509Certificate, at position: Int, in path: CertificatePath, covered: X509RevocationReasons, _ time: Int64
    ) throws(CertificateError) -> Choice? {
        let issuerHash = TrustStore.hash(certificate.issuer.der)
        var best: Choice?
        for index in entries.indices where entries[index].issuerHash == issuerHash {
            let der = entries[index].der
            guard let list = try? X509RevocationList(derEncoded: der.span.bytes), list.issuer.der.bytesEqual(certificate.issuer.der),
                  // (Changes to another list: OpenSSL has to be told to use them.)
                  list.extension(.deltaCRLIndicator) == nil,
                  let issuer = Self.issuer(of: list, after: position, in: path) else { continue }
            var suitability: Suitability = issuer == position + 1 ? .isIssuers : []
            if !list.hasUnknownCriticalExtension { suitability.insert(.isUnderstood) }
            if list.validityProblem(at: time) == nil { suitability.insert(.isInForce) }
            var reasons = covered
            switch try list.scope(for: certificate) {
            case .unusable: continue
            case .other: break
            case let .covers(more):
                guard !more.isSubset(of: covered) else { continue }
                reasons.formUnion(more)
                suitability.insert(.isInScope)
            }
            if let best {
                guard suitability.rawValue > best.suitability.rawValue || (suitability == best.suitability && list.thisUpdate > best.issued) else { continue }
            }
            best = Choice(index: index, suitability: suitability, issuer: issuer, reasons: reasons, issued: list.thisUpdate)
        }
        return best
    }

    /// Which certificate of the path issued `list`: the first after `position` with its issuer's name and the key it names.
    private static func issuer(of list: borrowing X509RevocationList, after position: Int, in path: CertificatePath) -> Int? {
        path.certificates.indices.dropFirst(position + 1).first { index in
            let der = path.certificates[index]
            guard let issuer = try? X509Certificate(derEncoded: der.span.bytes) else { return false }
            return issuer.subject.der.bytesEqual(list.issuer.der) && list.namesKey(of: issuer)
        }
    }
}

private extension X509RevocationList {
    /// Which certificates a list is about, as far as one of them goes.
    enum Scope {
        /// It has entries of other issuers, or only some reasons, or contradicts itself: OpenSSL passes it over.
        case unusable
        /// It's about others.
        case other
        case covers(X509RevocationReasons)
    }

    var hasUnknownCriticalExtension: Bool {
        var all = extensions
        while let item = all.next() {
            guard item.isCritical else { continue }
            switch item.identifier {
            case .issuingDistributionPoint, .authorityKeyIdentifier, .deltaCRLIndicator: continue
            default: return true
            }
        }
        return false
    }

    func validityProblem(at time: Int64) -> CertificateError? {
        if time < thisUpdate.secondsSince1970 { return .revocationListNotYetValid }
        if let nextUpdate, time > nextUpdate.secondsSince1970 { return .revocationListExpired }
        return nil
    }

    /// Whether the authority key identifier, if there's one, is `issuer`'s in all it says: key identifier, issuer's issuer, and serial number.
    func namesKey(of issuer: borrowing X509Certificate) -> Bool {
        guard let item = self.extension(.authorityKeyIdentifier) else { return true }
        var reader = AlignedBytesReader(item.value)
        guard var fields = try? reader.readASN1(.sequence) else { return false }
        if fields.nextASN1Tag == .contextSpecific(0, constructed: false) {
            guard let identifier = try? fields.readASN1Contents(.contextSpecific(0, constructed: false)) else { return false }
            if let own = issuer.subjectKeyIdentifier, !own.bytesEqual(identifier) { return false }
        }
        if fields.nextASN1Tag == .contextSpecific(1, constructed: true) {
            guard let names = try? fields.readASN1Contents(.contextSpecific(1, constructed: true)), Self.directoryNames(in: names, contain: issuer.issuer.der) else { return false }
        }
        if fields.nextASN1Tag == .contextSpecific(2, constructed: false) {
            guard let number = try? fields.readASN1Contents(.contextSpecific(2, constructed: false)), number.bytesEqual(issuer.serialNumber) else { return false }
        }
        return true
    }

    /// Whether the list is about `certificate`, whose issuer it has: by the kinds of certificate it has, and by where it's found.
    func scope(for certificate: borrowing X509Certificate) throws(CertificateError) -> Scope {
        guard let item = self.extension(.issuingDistributionPoint) else { return try scope(for: certificate, foundAt: nil, isAnywhere: true) }
        guard let point = try? X509IssuingDistributionPoint(item.value), !point.isIndirect, !point.hasOnlySomeReasons else { return .unusable }
        switch (point.hasOnlyServerCertificates, point.hasOnlyAuthorityCertificates, point.hasOnlyAttributeCertificates) {
        case (false, false, false): if point.name == nil { return .unusable }
        case (true, false, false): if certificate.basicConstraints?.isCertificateAuthority == true { return .other }
        case (false, true, false): if certificate.basicConstraints?.isCertificateAuthority != true { return .other }
        case (false, false, true): return .other
        default: return .unusable
        }
        return try scope(for: certificate, foundAt: point.name, isAnywhere: point.name == nil)
    }

    /// - Parameters:
    ///   - name: Where the list says it's found.
    ///   - isAnywhere: Whether it doesn't say.
    private func scope(for certificate: borrowing X509Certificate, foundAt name: X509DistributionPointName?, isAnywhere: Bool) throws(CertificateError) -> Scope {
        if let item = certificate.extension(.cRLDistributionPoints) {
            do throws(BytesError) {
                var outer = AlignedBytesReader(item.value)
                var points = try outer.readASN1(.sequence)
                try outer.expectEnd()
                while !points.isAtEnd {
                    let point = try X509DistributionPoint(&points)
                    if let issuers = point.issuer, !Self.directoryNames(in: issuers, contain: issuer.der) { continue }
                    if isAnywhere || point.name == nil { return .covers(point.reasons) }
                    if let own = point.name, let name, own.isRelative == name.isRelative,
                       own.isRelative ? own.contents.bytesEqual(name.contents) : Self.names(in: own.contents, overlap: name.contents) {
                        return .covers(point.reasons)
                    }
                }
            } catch {
                throw .malformed
            }
        }
        // None of the certificate's, which stand for one more: the issuer's own name (RFC 5280, 6.3.3).
        if isAnywhere { return .covers(.all) }
        guard let name, !name.isRelative else { return .other }
        if Self.directoryNames(in: name.contents, contain: certificate.issuer.der) { return .covers(.all) }
        guard let item = certificate.extension(.issuerAlternativeName) else { return .other }
        var reader = AlignedBytesReader(item.value)
        guard let others = try? reader.readASN1Contents(.sequence), Self.names(in: others, overlap: name.contents) else { return .other }
        return .covers(.all)
    }

    /// Whether `name`, a `Name` element, is among `names` as a `directoryName` [4].
    static func directoryNames(in names: RawSpan, contain name: RawSpan) -> Bool {
        var reader = AlignedBytesReader(names)
        while let element = try? reader.readASN1Element() {
            if element.tag == .contextSpecific(4, constructed: true), names.extracting(element.contents).bytesEqual(name) { return true }
        }
        return false
    }

    /// The most pairs of names compared: a list is found in a place or two.
    static var maximumNameCount: Int { 64 }

    /// Whether two lists of names have one in common, among the first of each.
    static func names(in some: RawSpan, overlap others: RawSpan) -> Bool {
        var outer = AlignedBytesReader(some), outerCount = 0
        while outerCount < maximumNameCount, let one = try? outer.readASN1Element() {
            outerCount += 1
            var inner = AlignedBytesReader(others), innerCount = 0
            while innerCount < maximumNameCount, let other = try? inner.readASN1Element() {
                innerCount += 1
                if some.extracting(one.range).bytesEqual(others.extracting(other.range)) { return true }
            }
        }
        return false
    }
}
