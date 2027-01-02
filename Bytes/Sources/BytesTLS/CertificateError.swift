public import BytesCrypto

/// Why a certificate chain was refused.
///
/// `description` is the sentence OpenSSL's `X509_verify_cert_error_string` has for the same problem where it has one, and
/// ``openSSLCode`` its number (`openssl verify`'s "error 20"), so a tool can report failures as those built on OpenSSL do.
public enum CertificateError: Error, Hashable, Sendable, CaseIterable {
    /// No certificate, or one that isn't strict DER of RFC 5280's structure (a repeated extension, or differing inner and
    /// outer signature algorithms, included), or an extension or trust store that can't be read.
    case malformed
    /// No trusted certificate, and none the peer sent, issued the last certificate of any path.
    case unableToGetLocalIssuer
    /// The server's certificate is self-signed and not in the trust store.
    case selfSigned
    /// The path ends in a self-signed certificate that isn't in the trust store.
    case selfSignedInChain
    /// A certificate's `notAfter` has passed.
    case expired
    /// A certificate's `notBefore` is still to come.
    case notYetValid
    /// No subject alternative name is the host's (common names aren't looked at).
    case hostNameMismatch
    /// A critical extension that this verifier doesn't implement, or a name of a kind that's constrained and can't be compared.
    case unsupportedCriticalExtension
    /// A signature doesn't verify with its issuer's key.
    case signatureFailure
    /// More intermediate certificates than an issuer's path length constraint allows.
    case pathLengthExceeded
    /// More certificates in every path, or more signatures to check, than the verifier's limits.
    case chainTooLong
    /// An issuer isn't a certificate authority: no basic constraints saying so, or a key usage without `keyCertSign`.
    case notCertificateAuthority
    /// A certificate isn't for TLS servers: an extended key usage without `serverAuth`, or a server key that may not sign.
    case wrongPurpose
    /// A name in the chain is outside an issuer's permitted names, or inside its excluded ones.
    case nameConstraintViolation
    /// An RSA key of fewer than 2,048 bits.
    case weakKey
    /// A signature over MD5, SHA-1, or SHA-224.
    case weakHash
    /// A key or signature algorithm BytesCrypto doesn't verify with (Ed448, other curves, RSA over 8,192 bits).
    case unsupportedAlgorithm
    /// The path ends in a trusted certificate that isn't self-signed, and whose issuer isn't trusted: with revocation lists that's no end.
    case unableToGetIssuer
    /// A revocation list has a certificate on it (``CertificateVerifier/revocationLists``).
    case revoked
    /// There are revocation lists, and none for a certificate in the path.
    case unableToGetRevocationList
    /// A revocation list isn't strict DER of RFC 5280's structure, or there's none in the text given.
    case malformedRevocationList
    /// A revocation list's signature doesn't verify with the key of the certificate's issuer.
    case revocationListSignatureFailure
    /// A revocation list's `thisUpdate` is still to come.
    case revocationListNotYetValid
    /// A revocation list's `nextUpdate` has passed.
    case revocationListExpired
    /// The issuer has a key usage without `cRLSign`.
    case notRevocationListSigner
    /// A revocation list, or an entry of it, has a critical extension that this verifier doesn't implement.
    case unsupportedCriticalRevocationListExtension
    /// The issuer's revocation list is about other certificates than this one: only authorities', say.
    case differentRevocationListScope

    /// OpenSSL's `X509_V_ERR_…` number for the problem; `X509_V_ERR_UNSPECIFIED` (1) where it has none.
    public var openSSLCode: Int {
        switch self {
        case .malformed, .unsupportedAlgorithm, .malformedRevocationList: 1
        case .unableToGetIssuer: 2
        case .unableToGetRevocationList: 3
        case .signatureFailure: 7
        case .revocationListSignatureFailure: 8
        case .notYetValid: 9
        case .expired: 10
        case .revocationListNotYetValid: 11
        case .revocationListExpired: 12
        case .selfSigned: 18
        case .selfSignedInChain: 19
        case .unableToGetLocalIssuer: 20
        case .chainTooLong: 22
        case .revoked: 23
        case .notCertificateAuthority: 79
        case .pathLengthExceeded: 25
        case .wrongPurpose: 26
        case .unsupportedCriticalExtension: 34
        case .notRevocationListSigner: 35
        case .unsupportedCriticalRevocationListExtension: 36
        case .differentRevocationListScope: 44
        case .nameConstraintViolation: 47
        case .hostNameMismatch: 62
        case .weakKey: 66
        case .weakHash: 68
        }
    }
}

public extension CertificateError {
    /// What the server is told (``TLSClientConnection/rejectCertificate(_:)``).
    var alert: TLSAlert {
        switch self {
        case .expired, .notYetValid: .certificateExpired
        case .unableToGetLocalIssuer, .unableToGetIssuer, .selfSigned, .selfSignedInChain: .unknownCA
        case .revoked: .certificateRevoked
        default: .badCertificate
        }
    }
}

extension CertificateError: CustomStringConvertible {
    /// OpenSSL's sentence for the problem, or one like it.
    public var description: String {
        switch self {
        case .malformed: "malformed certificate"
        case .unableToGetLocalIssuer: "unable to get local issuer certificate"
        case .selfSigned: "self-signed certificate"
        case .selfSignedInChain: "self-signed certificate in certificate chain"
        case .expired: "certificate has expired"
        case .notYetValid: "certificate is not yet valid or the system clock is incorrect"
        case .hostNameMismatch: "hostname mismatch"
        case .unsupportedCriticalExtension: "unhandled critical extension"
        case .signatureFailure: "certificate signature failure"
        case .pathLengthExceeded: "path length constraint exceeded"
        case .chainTooLong: "certificate chain too long"
        case .notCertificateAuthority: "invalid CA certificate"
        case .wrongPurpose: "unsuitable certificate purpose"
        case .nameConstraintViolation: "permitted subtree violation"
        case .weakKey: "EE certificate key too weak"
        case .weakHash: "CA signature digest algorithm too weak"
        case .unsupportedAlgorithm: "unsupported certificate key or signature algorithm"
        case .unableToGetIssuer: "unable to get issuer certificate"
        case .revoked: "certificate revoked"
        case .unableToGetRevocationList: "unable to get certificate CRL"
        case .malformedRevocationList: "malformed CRL"
        case .revocationListSignatureFailure: "CRL signature failure"
        case .revocationListNotYetValid: "CRL is not yet valid"
        case .revocationListExpired: "CRL has expired"
        case .notRevocationListSigner: "key usage does not include CRL signing"
        case .unsupportedCriticalRevocationListExtension: "unhandled critical CRL extension"
        case .differentRevocationListScope: "different CRL scope"
        }
    }
}
