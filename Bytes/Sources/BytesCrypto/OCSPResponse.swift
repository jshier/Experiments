public import Bytes

/// An Online Certificate Status Protocol response (RFC 6960), parsed in place: what a certificate's issuer, or someone it lets
/// speak for it, says about the certificate at some time. Servers staple one to their certificate (RFC 6066, 8).
///
/// ```swift
/// let response = try OCSPResponse(derEncoded: stapled.span.bytes)
/// guard response.isSuccessful, response.isSigned(by: issuer) else { … }
/// guard let status = try response.status(of: certificate, issuedBy: issuer) else { … }
/// if status.state == .good, status.thisUpdate.secondsSince1970 <= now { … }
/// ```
///
/// That alone isn't a check: the signer must be the certificate's issuer or allowed by it, and the statement recent. BytesTLS's
/// `CertificateVerifier.verifyStatus(_:chain:unixTime:)` does all of it.
///
/// The response is `~Escapable`: it borrows the DER. Strict DER, as ``X509Certificate`` has it. Extensions are passed over, critical
/// ones too, as OpenSSL does it.
public struct OCSPResponse: ~Escapable {
    /// The responder's `responseStatus`: 0 (successful), 1 (malformedRequest), 2 (internalError), 3 (tryLater), 5 (sigRequired),
    /// 6 (unauthorized), or another number.
    public let responseStatus: Int
    /// The `ResponseData` element, tag and length included: the bytes signed. Empty without a statement.
    private let signedPart: RawSpan
    private let algorithm: X509Algorithm
    private let signature: RawSpan
    /// The signer's `Name` element, or the SHA-1 hash of its key.
    package let signerName: RawSpan?
    package let signerKeyHash: RawSpan?
    /// The contents of the sequence of statements.
    private let statements: RawSpan
    /// The certificates that came with it: elements, one after the other.
    private let certificateList: RawSpan

    /// Parses the DER encoding of one response.
    ///
    /// - Parameter der: The response's bytes, and nothing after them.
    /// - Throws: ``BytesError/insufficientData`` if it's cut short; ``BytesError/trailingData`` if bytes follow it;
    ///   ``BytesError/mismatch`` if an element has the wrong tag; ``BytesError/invalidValue`` for any other violation of DER or of
    ///   RFC 6960's structure, for a response of a kind other than `id-pkix-ocsp-basic`, and for a successful one without a statement.
    @_lifetime(copy der)
    public init(derEncoded der: RawSpan) throws(BytesError) {
        var outer = AlignedBytesReader(der)
        var fields = try outer.readASN1(.sequence)
        try outer.expectEnd()
        let nothing = der.extracting(0..<0)
        // OCSPResponse ::= SEQUENCE { responseStatus ENUMERATED, responseBytes [0] EXPLICIT SEQUENCE { type, OCTET STRING } OPTIONAL }.
        responseStatus = try X509Layout.smallInteger(fields.readASN1Contents(.enumerated))
        guard responseStatus == 0 else {
            // (There's nothing more in one that failed, or nothing of use.)
            (signedPart, signature, statements, certificateList) = (nothing, nothing, nothing, nothing)
            (signerName, signerKeyHash) = (nil, nil)
            algorithm = X509Algorithm(identifier: nothing, parameters: nil)
            return
        }
        let explicit0 = ASN1Tag.contextSpecific(0, constructed: true)
        guard fields.nextASN1Tag == explicit0 else { throw .invalidValue }
        var wrapper = try fields.readASN1(explicit0)
        try fields.expectEnd()
        var typed = try wrapper.readASN1(.sequence)
        try wrapper.expectEnd()
        guard try ASN1ObjectIdentifier.basicOCSPResponse.matches(typed.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
        var contents = try AlignedBytesReader(typed.readASN1Contents(.octetString))
        try typed.expectEnd()

        // BasicOCSPResponse ::= SEQUENCE { tbsResponseData, signatureAlgorithm, signature BIT STRING, certs [0] EXPLICIT SEQUENCE OF OPTIONAL }.
        var basic = try contents.readASN1(.sequence)
        try contents.expectEnd()
        let start = basic.position
        var data = try basic.readASN1(.sequence)
        signedPart = basic.bytes(since: start)
        algorithm = try X509Layout.algorithm(&basic)
        signature = try X509Layout.readBitString(&basic, .bitString, allowingUnusedBits: false)
        if basic.nextASN1Tag == explicit0 {
            var wrapper = try basic.readASN1(explicit0)
            certificateList = try wrapper.readASN1Contents(.sequence)
            try wrapper.expectEnd()
        } else {
            certificateList = nothing
        }
        try basic.expectEnd()

        // ResponseData ::= SEQUENCE { version [0] EXPLICIT INTEGER DEFAULT v1, responderID, producedAt, responses, responseExtensions [1] OPTIONAL }.
        if data.nextASN1Tag == explicit0 {
            var version = try data.readASN1(explicit0)
            guard try version.readASN1SmallInteger() == 0 else { throw .invalidValue }
            try version.expectEnd()
        }
        let byName = ASN1Tag.contextSpecific(1, constructed: true)
        if data.nextASN1Tag == byName {
            let name = try data.readASN1Contents(byName)
            var reader = AlignedBytesReader(name)
            _ = try reader.readASN1Element(.sequence)
            try reader.expectEnd()
            signerName = name
            signerKeyHash = nil
        } else {
            var wrapper = try data.readASN1(.contextSpecific(2, constructed: true))
            signerKeyHash = try wrapper.readASN1Contents(.octetString)
            try wrapper.expectEnd()
            signerName = nil
        }
        _ = try Self.readTime(&data)
        statements = try data.readASN1Contents(.sequence)
        let extensions = ASN1Tag.contextSpecific(1, constructed: true)
        if data.nextASN1Tag == extensions { _ = try data.readASN1Element(extensions) }
        try data.expectEnd()
        // All of them, so that none is found malformed later.
        var all = AlignedBytesReader(statements)
        while !all.isAtEnd { _ = try Statement(&all) }
    }

    /// Whether the responder answered: only then is there a statement.
    public var isSuccessful: Bool { responseStatus == 0 }

    /// Whether the response's signature verifies with `signer`'s public key, by the algorithms ``X509Certificate/isSigned(by:)`` takes.
    ///
    /// - Parameter signer: The certificate whose key should have signed it.
    /// - Returns: `true` if the signature is valid; `false` for an invalid signature, an unsupported algorithm or key, a key that doesn't
    ///   match the algorithm, or a response without a statement.
    public func isSigned(by signer: borrowing X509Certificate) -> Bool {
        isSuccessful && X509Certificate.isValidSignature(signature, algorithm, for: signedPart, by: signer)
    }

    /// Whether `certificate` is the one the response names as its signer's: that it is, only the signature says.
    ///
    /// - Parameter certificate: The certificate.
    /// - Returns: Whether it has the name, or the key, that's given.
    public func namesAsSigner(_ certificate: borrowing X509Certificate) -> Bool {
        if let signerName { return signerName.bytesEqual(certificate.subject.der) }
        guard let signerKeyHash else { return false }
        let hash = SHA1.hash(certificate.publicKey)
        return signerKeyHash.bytesEqual(hash.span.bytes)
    }

    /// The certificates that came with the response: the signer's, if it isn't the issuer.
    ///
    /// - Parameter limit: No more than this many.
    /// - Returns: Their DER (not parsed).
    /// - Throws: ``BytesError`` if they aren't DER elements.
    public func certificates(limit: Int) throws(BytesError) -> [[UInt8]] {
        var reader = AlignedBytesReader(certificateList), all: [[UInt8]] = []
        while !reader.isAtEnd, all.count < limit {
            let start = reader.position
            _ = try reader.readASN1Element(.sequence)
            all.append([UInt8](copying: reader.bytes(since: start)))
        }
        return all
    }
}

// MARK: - Statements

public extension OCSPResponse {
    /// What's said of a certificate.
    struct Status: Hashable, Sendable {
        /// The certificate's state.
        public enum State: Hashable, Sendable {
            /// Not revoked, as far as the responder knows.
            case good
            /// Revoked, for the reason given (RFC 5280's `CRLReason`), if one is.
            case revoked(reason: Int?)
            /// The responder doesn't know the certificate.
            case unknown
        }

        /// The certificate's state.
        public var state: State
        /// When this was known to be so.
        public var thisUpdate: X509Time
        /// When there will be news, or nil if there may be any time.
        public var nextUpdate: X509Time?
    }

    /// What the response says of `certificate`: the first statement naming it by SHA-1 hashes of its issuer's name and key and its serial
    /// number, the form RFC 5019 has every responder and client use. (No secret, and no signature, rests on those hashes.)
    ///
    /// - Parameters:
    ///   - certificate: The certificate.
    ///   - issuer: Its issuer's.
    /// - Returns: The status, or nil if the response has none for it.
    func status(of certificate: borrowing X509Certificate, issuedBy issuer: borrowing X509Certificate) -> Status? {
        var all = AlignedBytesReader(statements)
        while let statement = try? Statement(&all) {
            if ASN1ObjectIdentifier.sha1.matches(statement.hashAlgorithm), statement.isAbout(issuer), statement.serialNumber.bytesEqual(certificate.serialNumber) {
                return statement.status
            }
        }
        return nil
    }

    /// Whether every statement is about a certificate `issuer` issued, and there's one: only then may it, or who it says, sign them all.
    ///
    /// - Parameter issuer: The issuer's certificate.
    /// - Returns: Whether they are. Statements naming the issuer by hashes other than SHA-1 and SHA-2's are about nobody.
    func isOnly(aboutCertificatesOf issuer: borrowing X509Certificate) -> Bool {
        var all = AlignedBytesReader(statements), count = 0
        // One hash of the issuer for all that name it alike: there can be many statements.
        var last = statements.extracting(0..<0)
        while !all.isAtEnd {
            guard let statement = try? Statement(&all) else { return false }
            if count > 0, statement.issuer.bytesEqual(last) { continue }
            // (There are four hash functions to name it by.)
            guard count < 4, statement.isAbout(issuer) else { return false }
            last = statement.issuer
            count += 1
        }
        return count > 0
    }
}

private extension OCSPResponse {
    /// Reads a time, which is a `GeneralizedTime` in OCSP whatever the year.
    static func readTime(_ reader: inout AlignedBytesReader) throws(BytesError) -> X509Time {
        let element = try reader.readASN1Element(.generalizedTime)
        return try X509Time(contents: reader.span.extracting(element.contents), tag: element.tag)
    }

    /// `SingleResponse ::= SEQUENCE { certID, certStatus, thisUpdate, nextUpdate [0] EXPLICIT OPTIONAL, singleExtensions [1] EXPLICIT OPTIONAL }`.
    struct Statement: ~Escapable {
        /// The issuer in the certificate's ID: the hash algorithm and the hashes of its name and key, as they're encoded.
        let issuer: RawSpan
        let hashAlgorithm: RawSpan
        let issuerNameHash: RawSpan
        let issuerKeyHash: RawSpan
        let serialNumber: RawSpan
        let status: Status

        @_lifetime(copy reader)
        init(_ reader: inout AlignedBytesReader) throws(BytesError) {
            var fields = try reader.readASN1(.sequence)
            // CertID ::= SEQUENCE { hashAlgorithm, issuerNameHash OCTET STRING, issuerKeyHash OCTET STRING, serialNumber INTEGER }.
            var identifier = try fields.readASN1(.sequence)
            let start = identifier.position
            hashAlgorithm = try X509Layout.algorithm(&identifier).identifier
            issuerNameHash = try identifier.readASN1Contents(.octetString)
            issuerKeyHash = try identifier.readASN1Contents(.octetString)
            issuer = identifier.bytes(since: start)
            serialNumber = try identifier.readASN1Contents(.integer)
            try X509Layout.checkInteger(serialNumber)
            try identifier.expectEnd()

            let state: Status.State
            let element = try fields.readASN1Element()
            var value = AlignedBytesReader(fields.span.extracting(element.contents))
            switch element.tag {
            case .contextSpecific(0, constructed: false):
                try value.expectEnd()
                state = .good
            case .contextSpecific(1, constructed: true):
                _ = try OCSPResponse.readTime(&value)
                if value.isAtEnd { state = .revoked(reason: nil) } else {
                    var wrapper = try value.readASN1(.contextSpecific(0, constructed: true))
                    state = try .revoked(reason: X509Layout.smallInteger(wrapper.readASN1Contents(.enumerated)))
                    try wrapper.expectEnd()
                    try value.expectEnd()
                }
            case .contextSpecific(2, constructed: false):
                try value.expectEnd()
                state = .unknown
            default: throw .mismatch
            }
            let thisUpdate = try OCSPResponse.readTime(&fields)
            var nextUpdate: X509Time?
            let nextTag = ASN1Tag.contextSpecific(0, constructed: true), extensions = ASN1Tag.contextSpecific(1, constructed: true)
            if fields.nextASN1Tag == nextTag {
                var wrapper = try fields.readASN1(nextTag)
                nextUpdate = try OCSPResponse.readTime(&wrapper)
                try wrapper.expectEnd()
            }
            if fields.nextASN1Tag == extensions { _ = try fields.readASN1Element(extensions) }
            try fields.expectEnd()
            status = Status(state: state, thisUpdate: thisUpdate, nextUpdate: nextUpdate)
        }

        /// Whether the ID names `issuer`.
        func isAbout(_ issuer: borrowing X509Certificate) -> Bool {
            let name = issuer.subject.der, key = issuer.publicKey
            if ASN1ObjectIdentifier.sha1.matches(hashAlgorithm) {
                let nameHash = SHA1.hash(name), keyHash = SHA1.hash(key)
                return issuerNameHash.bytesEqual(nameHash.span.bytes) && issuerKeyHash.bytesEqual(keyHash.span.bytes)
            }
            if ASN1ObjectIdentifier.sha256.matches(hashAlgorithm) {
                let nameHash = SHA256.hash(name), keyHash = SHA256.hash(key)
                return issuerNameHash.bytesEqual(nameHash.span.bytes) && issuerKeyHash.bytesEqual(keyHash.span.bytes)
            }
            if ASN1ObjectIdentifier.sha384.matches(hashAlgorithm) {
                let nameHash = SHA384.hash(name), keyHash = SHA384.hash(key)
                return issuerNameHash.bytesEqual(nameHash.span.bytes) && issuerKeyHash.bytesEqual(keyHash.span.bytes)
            }
            if ASN1ObjectIdentifier.sha512.matches(hashAlgorithm) {
                let nameHash = SHA512.hash(name), keyHash = SHA512.hash(key)
                return issuerNameHash.bytesEqual(nameHash.span.bytes) && issuerKeyHash.bytesEqual(keyHash.span.bytes)
            }
            return false
        }
    }
}

package extension ASN1ObjectIdentifier {
    /// `id-pkix-ocsp-basic`, 1.3.6.1.5.5.7.48.1.1: the only kind of response there is.
    internal static var basicOCSPResponse: Self { Self(known: [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x01]) }
    /// `id-pkix-ocsp-nocheck`, 1.3.6.1.5.5.7.48.1.5: a signer's certificate that isn't itself to be looked for in lists.
    static var ocspNoCheck: Self { Self(known: [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x05]) }
}
