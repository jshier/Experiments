internal import Bytes
internal import BytesCrypto
internal import BytesTLS
internal import Darwin
internal import HTTPBytes

/// What a server said of itself as TLS was set up with it, or an `https` proxy did, and what came of checking that: for `-v`, and `-w`'s `%{certs}`, `%{num_certs}`, and
/// `%{ssl_verify_result}`. It's there only if ``TransferOptions/wantsCertificates`` asked for it, and then for a handshake that failed by it, too.
///
/// A class, as a ``TransferInfo``, which is copied often, has one word for it.
public final class ServerCertificates: Sendable {
    /// Who checked them.
    enum Judge { case nobody, roots, system }

    /// The certificates as they were sent, DER, the server's own first. Empty if the session goes on from an earlier one: then nothing was sent.
    public let sent: [[UInt8]]
    /// Those that lead from the server's own, which is first, to one that's trusted; empty if they weren't found good, or if it was macOS that did.
    public let path: [[UInt8]]
    /// What's wrong with them by OpenSSL's count (`X509_V_ERR_…`), 0 for nothing. It's 1 if they're another host's, as curl has it. With `-k` it's what would have been
    /// wrong without a root to trust: 18 to 20, or the dates.
    public let verifyResult: Int
    /// The same in OpenSSL's words; `nil` for nothing.
    public let problem: String?
    /// Whether they're a proxy's.
    public let isProxy: Bool
    /// The server's own, and whom it was asked to be.
    private let own: [UInt8], host: [UInt8]
    private let judge: Judge

    /// - Parameters:
    ///   - chain: What the server sent, now or, in a session that's gone on with, then.
    ///   - path: The path found, if one was.
    private init(_ chain: [[UInt8]], host: [UInt8], path: VerifiedChain?, problem: CertificateError?, by judge: Judge, isProxy: Bool, isResumed: Bool) {
        sent = isResumed ? [] : chain
        // (Where nothing was sent there's none to show, as curl has it.)
        self.path = isResumed ? [] : path?.certificates ?? []
        (self.host, self.judge, self.isProxy, own) = (host, judge, isProxy, chain.first ?? [])
        self.problem = problem?.description
        verifyResult = switch problem {
        case nil: 0
        case .hostNameMismatch: 1
        case let problem?: problem.openSSLCode
        }
    }

    /// Those that were checked.
    ///
    /// - Parameter path: `nil` if they're trusted by macOS alone.
    convenience init(_ chain: [[UInt8]], host: [UInt8], foundGoodBy path: VerifiedChain?, isProxy: Bool, isResumed: Bool = false) {
        self.init(chain, host: host, path: path, problem: nil, by: path == nil && !isResumed ? .system : .roots, isProxy: isProxy, isResumed: isResumed)
    }

    convenience init(_ chain: [[UInt8]], host: [UInt8], refusedFor problem: CertificateError, isProxy: Bool) {
        self.init(chain, host: host, path: nil, problem: problem, by: .roots, isProxy: isProxy, isResumed: false)
    }

    /// Those nobody asked about (`-k`).
    convenience init(unchecked chain: [[UInt8]], host: [UInt8], isProxy: Bool, isResumed: Bool = false, unixTime: Int = Int(Timestamp.now.seconds)) {
        self.init(chain, host: host, path: nil, problem: Self.problem(with: chain, host: host, at: unixTime), by: .nobody, isProxy: isProxy, isResumed: isResumed)
    }

    /// What OpenSSL says of a chain when nobody minds: it knows no roots, goes on past what it finds, and keeps the last. That's the server's own certificate's dates, or else
    /// something else about that one, or else that it leads nowhere.
    private static func problem(with chain: [[UInt8]], host: [UInt8], at time: Int) -> CertificateError? {
        if let own = chain.first, let certificate = try? X509Certificate(derEncoded: own.span.bytes) {
            if time > certificate.notAfter.secondsSince1970 { return .expired }
            if time < certificate.notBefore.secondsSince1970 { return .notYetValid }
        }
        func problem(trusting certificates: some Sequence<[UInt8]>) -> CertificateError? {
            guard let store = try? TrustStore(der: Array(certificates)) else { return .malformed }
            var verifier = CertificateVerifier(trustStore: store)
            verifier.serverKeyUsage = .asOpenSSL
            do { _ = try verifier.verify(chain: chain, host: host.span.bytes, unixTime: time) } catch { return error == .hostNameMismatch ? nil : error }
            return nil
        }
        // (Trusted itself, it has only its own faults.)
        return problem(trusting: chain.prefix(1)) ?? problem(trusting: [])
    }

    // MARK: Shown

    /// What `-v` says of them, line by line, in curl's words where it has some.
    public var summary: [String] {
        // (Copies of the references: a span can't borrow a property.)
        let own = own, host = host
        guard let certificate = try? X509Certificate(derEncoded: own.span.bytes) else { return [] }
        var lines = [
            isProxy ? "Proxy certificate:" : "Server certificate:", "  subject: \(certificate.subject.text(.semicolons))", "  start date: \(certificate.notBefore.text)",
            "  expire date: \(certificate.notAfter.text)", "  issuer: \(certificate.issuer.text(.semicolons))",
        ]
        for (level, certificate) in (path.isEmpty ? sent : path).enumerated() {
            guard let certificate = try? X509Certificate(derEncoded: certificate.span.bytes) else { continue }
            lines.append("  Certificate level \(level): Public key type \(Self.keyDescription(certificate)), signed using \(Self.name(of: certificate.signatureAlgorithm))")
        }
        if judge != .nobody {
            let bare = HTTPHost.withoutBrackets(host.span.bytes), isAddress = IPAddress(parsing: bare) != nil, shown = String(decoding: [UInt8](copying: bare), as: UTF8.self)
            lines.append(certificate.alternativeName(for: bare).map { "  subjectAltName: \"\(shown)\" matches cert's \(isAddress ? "IP address!" : "\"\($0)\"")" }
                ?? " subjectAltName does not match hostname \(shown)")
        }
        let verdict = switch (problem, judge) {
        case (nil, .system): "SSL certificate verified via Apple SecTrust."
        case (nil, _): "SSL certificate verified."
        case let (problem?, judge): "SSL certificate verify result: \(problem) (\(verifyResult))\(judge == .nobody ? ", continuing anyway." : "")"
        }
        return lines + [verdict]
    }

    /// `%{certs}`: for each one sent its names, numbers, algorithms, and dates, a line each, and then itself as PEM. (curl has the extensions, the key, and the signature too, as
    /// OpenSSL prints them.)
    public var details: [UInt8] {
        var text: [UInt8] = []
        for der in sent {
            guard let certificate = try? X509Certificate(derEncoded: der.span.bytes) else { continue }
            let serial = certificate.serialNumber
            // (A positive number whose first bit is set has a zero before it. None is negative, or so the standard says.)
            let digits = serial.byteCount > 1 && serial.byte(at: 0) == 0 ? serial.extracting(droppingFirst: 1) : serial
            text += "Subject:\(certificate.subject.text(.commas))\nIssuer:\(certificate.issuer.text(.commas))\nVersion:\(certificate.version - 1)\nSerial Number:".utf8
            text.append(asciiHexadecimalOf: digits)
            text += "\nSignature Algorithm:\(Self.name(of: certificate.signatureAlgorithm))\nPublic Key Algorithm:\(Self.name(of: certificate.publicKeyAlgorithm))\n".utf8
            text += "Start date:\(certificate.notBefore.text)\nExpire date:\(certificate.notAfter.text)\n".utf8
            text += PEM.encode(der.span.bytes, label: "CERTIFICATE").utf8
        }
        return text
    }

    private static func name(of algorithm: ASN1ObjectIdentifier) -> String { algorithm.algorithmName ?? algorithm.description }

    /// `EC/prime256v1 (256/128 Bits/secBits)`.
    private static func keyDescription(_ certificate: borrowing X509Certificate) -> String {
        let bitCount = certificate.publicKeyBitCount ?? 0
        let (name, strength): (String, Int) = switch Self.name(of: certificate.publicKeyAlgorithm) {
        case "rsaEncryption": ("RSA", factoringStrength(ofBitCount: bitCount))
        case "rsassaPss": ("RSA-PSS", factoringStrength(ofBitCount: bitCount))
        case "id-ecPublicKey": ("EC/\(certificate.namedCurve.map(Self.name) ?? "unknown")", Swift.min(bitCount / 2, 256))
        case let name: (name, bitCount / 2)
        }
        return "\(name) (\(bitCount)/\(strength) Bits/secBits)"
    }

    /// From which length on an RSA modulus is worth another 8 bits of a cipher's key: what the number field sieve takes by NIST's formula (FIPS 140-2's implementation guidance, 7.5),
    /// (1.923 ∛(n ln 2) ∛(ln(n ln 2))² - 4.69) / ln 2, rounded as OpenSSL does. (As numbers, for a launch is spared three functions of libSystem's to look up.)
    private static let factoringSteps = [
        16, 41, 81, 137, 213, 308, 425, 565, 729, 919, 1137, 1382, 1657, 1962, 2300, 2670, 3074, 3513, 3989, 4501, 5052, 5642, 6272, 6944, 7681,
    ]

    private static func factoringStrength(ofBitCount bitCount: Int) -> Int { 8 * factoringSteps.count { $0 <= bitCount } }
}
