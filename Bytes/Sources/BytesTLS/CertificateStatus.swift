internal import Bytes
internal import BytesCrypto

// OCSP stapling (RFC 6066, 8, and RFC 6960): whether what a server sent along with its certificate says that the certificate is good.

/// Why a server's OCSP response doesn't show its certificate to be good: `description` is what curl says of it with `--cert-status`.
public enum CertificateStatusError: Error, Hashable, Sendable {
    /// The server sent none.
    case missing
    /// It isn't DER of RFC 6960's structure.
    case malformed
    /// The responder didn't answer the question: its `responseStatus`.
    case unsuccessful(Int)
    /// It isn't signed by the certificate's issuer, or by someone with a certificate for that (`id-kp-OCSPSigning`) from the issuer.
    case untrusted
    /// It says nothing of the certificate.
    case otherCertificate
    /// It isn't in force: older than four days, past its end, or from the future.
    case outdated
    /// The certificate is revoked, for the reason given (RFC 5280's `CRLReason`), if one is.
    case revoked(reason: Int?)
    /// The responder doesn't know the certificate.
    case unknown
}

extension CertificateStatusError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .missing: return "No OCSP response received"
        case .malformed: return "Invalid OCSP response"
        case let .unsuccessful(status):
            let name = switch status {
            case 1: "malformedrequest"
            case 2: "internalerror"
            case 3: "trylater"
            case 5: "sigrequired"
            case 6: "unauthorized"
            default: "(UNKNOWN)"
            }
            return "Invalid OCSP response status: \(name) (\(status))"
        case .untrusted: return "OCSP response verification failed"
        case .otherCertificate: return "Could not find certificate ID in OCSP response"
        case .outdated: return "OCSP response has expired"
        case let .revoked(reason):
            let name = switch reason {
            case 0: "unspecified"
            case 1: "keyCompromise"
            case 2: "cACompromise"
            case 3: "affiliationChanged"
            case 4: "superseded"
            case 5: "cessationOfOperation"
            case 6: "certificateHold"
            case 8: "removeFromCRL"
            case 9: "privilegeWithdrawn"
            case 10: "aACompromise"
            default: "(UNKNOWN)"
            }
            return "SSL certificate revocation reason: \(name) (\(reason ?? -1))"
        case .unknown: return "SSL server certificate status verification FAILED"
        }
    }
}

public extension CertificateVerifier {
    /// How far a response's times may be off, and how old it may be, in seconds: curl's five minutes and four days.
    package static var statusTimeTolerance: Int64 { 300 }
    package static var maximumStatusAge: Int64 { 345_600 }

    /// Checks the OCSP response a server sent with its certificate (``TLSClientConnection/certificateStatus``). Returning is the only way
    /// to say that it shows the certificate to be good.
    ///
    /// ```swift
    /// try verifier.verify(chain: tls.certificateChain, host: host, unixTime: now)
    /// try verifier.verifyStatus(tls.certificateStatus, chain: tls.certificateChain, unixTime: now)
    /// ```
    ///
    /// The chain is verified already, by ``verify(chain:host:unixTime:)``: nothing it would say is said here. The response must be signed by
    /// the certificate's issuer, or by a certificate that the issuer signed for OCSP, which the response may bring along and whose path to
    /// the store is checked as a server's is; and it must say, by a statement in force, that the certificate is good.
    ///
    /// - Parameters:
    ///   - response: The response's DER, or nil if the server sent none.
    ///   - chain: The certificates' DER as the server sent them, its own first.
    ///   - unixTime: The time, in seconds since 1970.
    /// - Throws: ``CertificateStatusError``.
    func verifyStatus(_ response: [UInt8]?, chain: [[UInt8]], unixTime: Int) throws(CertificateStatusError) {
        guard let response else { throw .missing }
        let parsed: OCSPResponse
        do throws(BytesError) { parsed = try OCSPResponse(derEncoded: response.span.bytes) } catch { throw .malformed }
        guard parsed.isSuccessful else { throw .unsuccessful(parsed.responseStatus) }

        let time = Int64(unixTime)
        guard let leafDER = chain.first, let leaf = try? X509Certificate(derEncoded: leafDER.span.bytes),
              let path = path(from: leaf, leafDER, others: chain, at: time)?.certificates,
              isTrusted(parsed, path: path, at: time) else { throw .untrusted }

        // (A certificate trusted by itself issued itself, or its issuer isn't known.)
        let issuerDER = path[min(1, path.count - 1)]
        guard let issuer = try? X509Certificate(derEncoded: issuerDER.span.bytes), let status = parsed.status(of: leaf, issuedBy: issuer) else {
            throw .otherCertificate
        }
        let issued = status.thisUpdate.secondsSince1970
        guard issued <= time + Self.statusTimeTolerance, issued >= time - Self.maximumStatusAge else { throw .outdated }
        if let next = status.nextUpdate?.secondsSince1970 {
            guard next >= time - Self.statusTimeTolerance, next >= issued else { throw .outdated }
        }
        switch status.state {
        case .good: return
        case let .revoked(reason): throw .revoked(reason: reason)
        case .unknown: throw .unknown
        }
    }

    /// The path from a certificate to the store, or nil without one.
    private func path(from certificate: borrowing X509Certificate, _ der: [UInt8], others: [[UInt8]], at time: Int64) -> CertificatePath? {
        // (With lists, only a root ends a path: `verify` says why.)
        if trustStore.contains(certificate), revocationLists == nil || certificate.isSelfSigned {
            return CertificatePath(certificates: [der])
        }
        var search = PathSearch(chain: others, leaf: certificate, trustStore: trustStore, time: time, needsRoot: revocationLists != nil)
        guard search.reachesTrustedCertificate(from: certificate, count: 1, intermediates: 0) else { return nil }
        return search.foundPath
    }

    /// Whether whoever signed `response` may speak for the issuer of the certificates it's about.
    private func isTrusted(_ response: borrowing OCSPResponse, path: [[UInt8]], at time: Int64) -> Bool {
        // The signer is one of the path, or came along; the first with the name or key given, as OpenSSL has it.
        for (position, der) in path.enumerated() {
            guard let signer = try? X509Certificate(derEncoded: der.span.bytes), response.namesAsSigner(signer) else { continue }
            return response.isSigned(by: signer) && Self.mayAnswer(signer, issuer: position + 1 < path.count ? path[position + 1] : nil, response)
        }
        // (So many that a search looks at them all, and at the path's.)
        guard let brought = try? response.certificates(limit: Self.maximumSentCertificates - Self.maximumPathLength - 1) else { return false }
        for der in brought {
            guard let signer = try? X509Certificate(derEncoded: der.span.bytes), response.namesAsSigner(signer) else { continue }
            guard response.isSigned(by: signer), !signer.hasUnknownCriticalExtension, signer.keyProblem == nil, signer.validityProblem(at: time) == nil,
                  // (The search takes the first to be the server's.)
                  let ownPath = self.path(from: signer, der, others: [der] + brought + path, at: time) else { return false }
            if let revocationLists, signer.extension(.ocspNoCheck) == nil, revocationLists.problem(in: ownPath, at: time) != nil { return false }
            return Self.mayAnswer(signer, issuer: ownPath.certificates.count > 1 ? ownPath.certificates[1] : nil, response)
        }
        return false
    }

    /// Whether `signer` issued the certificates `response` is about, or `issuer`, who did, issued `signer`'s for this (RFC 6960, 4.2.2.2).
    private static func mayAnswer(_ signer: borrowing X509Certificate, issuer: [UInt8]?, _ response: borrowing OCSPResponse) -> Bool {
        if let issuer, let issuer = try? X509Certificate(derEncoded: issuer.span.bytes), response.isOnly(aboutCertificatesOf: issuer) {
            return signer.extendedKeyUsage?.contains(.ocspSigning) ?? false
        }
        return response.isOnly(aboutCertificatesOf: signer)
    }
}
