import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Foundation
import Testing
#if canImport(Security)
import Security
#endif

// X.509 parsing: the system's root certificates, Apple's Xcode archive signing chain, and chains OpenSSL makes at
// test time, each field checked against OpenSSL's `x509` output and Security (signatures verified with the parsed
// key, so the to-be-signed bytes, algorithm, signature, and key are all right). Then strict DER, PEM, and inputs cut
// short or with bytes flipped, which must throw or parse, never trap.

/// Homebrew's OpenSSL, else the system's LibreSSL.
let opensslPath: String? = ExternalTool.locate("openssl")

/// Whether `openssl` sets a certificate's dates (`-not_before`, `-not_after`: OpenSSL 3.4 and later), which
/// `GeneratedCertificates` needs. Ubuntu 24.04's is 3.0.
let opensslMakesCertificates: Bool = {
    guard let openssl = opensslPath, let output = try? ExternalTool.output(openssl, ["version"]) else { return false }
    let words = String(decoding: output, as: UTF8.self).split(separator: " ")
    guard words.count > 1, words[0] == "OpenSSL" else { return false }
    let version = words[1].split(separator: ".").compactMap { Int($0) }
    return version.count >= 2 && (version[0], version[1]) >= (3, 4)
}()

/// The system's root certificates as PEM: from `security` on Apple's platforms, else the CA bundle Debian and
/// Ubuntu install (Mozilla's roots, no Apple ones); nil if neither is available.
let systemRootsPEM: String? = {
    #if canImport(Darwin)
    (try? ExternalTool.output("/usr/bin/security", ["find-certificate", "-a", "-p", "/System/Library/Keychains/SystemRootCertificates.keychain"]))
        .map { String(decoding: $0, as: UTF8.self) }
    #else
    try? String(contentsOfFile: "/etc/ssl/certs/ca-certificates.crt", encoding: .utf8)
    #endif
}()

/// The certificate chain in an Apple Encrypted Archive's authentication data: Xcode's beta archive, when it's here.
/// The header is `AEA1`, the profile, the data's size (UInt32, little-endian), then the data: entries of a UInt32
/// size (itself included), a NUL-terminated key, and the value.
let xcodeArchiveChainPEM: String? = {
    let path = NSString(string: "~/Scratch/Xcode_27.3_beta_2.aea").expandingTildeInPath
    guard let handle = FileHandle(forReadingAtPath: path), let header = try? handle.read(upToCount: 12), header.count == 12,
          header.prefix(4) == Data("AEA1".utf8) else { return nil }
    let size = header[8..<12].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
    guard let data = try? handle.read(upToCount: size), data.count == size else { return nil }
    let bytes = [UInt8](data)
    var offset = 0
    while offset + 4 <= bytes.count {
        let length = bytes[offset..<offset + 4].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        guard length >= 4, offset + length <= bytes.count else { return nil }
        let entry = bytes[offset + 4..<offset + length]
        if let nul = entry.firstIndex(of: 0), String(decoding: entry[..<nul], as: UTF8.self) == "com.apple.ias.signature.certificate-chain" {
            return String(decoding: entry[(nul + 1)...], as: UTF8.self)
        }
        offset += length
    }
    return nil
}()

/// Certificates OpenSSL makes in a temporary directory: an ECDSA chain (P-384 root, P-256 intermediate and leaf),
/// an RSA leaf, and an RSA self-signed certificate, with the extensions the parser decodes.
struct GeneratedCertificates {
    let folder: TemporaryDirectory
    var directory: URL { folder.url }
    /// Name → PEM file.
    var files: [String: URL] = [:]

    static let config = """
    [req]
    distinguished_name = dn
    [dn]
    [root]
    basicConstraints = critical, CA:TRUE, pathlen:1
    keyUsage = critical, keyCertSign, cRLSign
    subjectKeyIdentifier = hash
    [intermediate]
    basicConstraints = critical, CA:TRUE, pathlen:0
    keyUsage = critical, digitalSignature, keyCertSign, cRLSign
    extendedKeyUsage = codeSigning, 1.2.840.113635.100.4.13
    [leaf]
    basicConstraints = CA:FALSE
    keyUsage = critical, digitalSignature, keyAgreement, decipherOnly
    extendedKeyUsage = serverAuth, clientAuth, codeSigning, timeStamping
    subjectAltName = DNS:example.com, DNS:*.example.org
    1.2.3.4.5.6.7 = ASN1:UTF8String:custom value
    [rsa]
    basicConstraints = critical, CA:TRUE
    keyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment
    """

    init?() {
        guard let openssl = opensslPath, let folder = try? TemporaryDirectory(prefix: "bytes-x509") else { return nil }
        self.folder = folder
        var isMade = false
        defer { if !isMade { folder.remove() } }
        guard (try? Self.config.write(to: directory.appendingPathComponent("openssl.cnf"), atomically: true, encoding: .utf8)) != nil else { return nil }
        let steps: [[String]] = [
            ["ecparam", "-name", "secp384r1", "-genkey", "-noout", "-out", "root.key"],
            ["req", "-x509", "-new", "-key", "root.key", "-utf8", "-subj", "/C=US/O=Bytes Tests/CN=Bytes Tëst Root ✓", "-sha384",
             "-not_before", "20260101000000Z", "-not_after", "20520229235959Z", "-set_serial", "0x00FF00112233445566778899AABBCCDDEEFF00",
             "-config", "openssl.cnf", "-extensions", "root", "-out", "root.pem"],
            ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "intermediate.key"],
            ["req", "-new", "-key", "intermediate.key", "-subj", "/O=Bytes Tests/OU=Signing/CN=Bytes Test Intermediate", "-config", "openssl.cnf", "-out", "intermediate.csr"],
            ["x509", "-req", "-in", "intermediate.csr", "-CA", "root.pem", "-CAkey", "root.key", "-set_serial", "0x80", "-sha384",
             "-not_before", "20260601120000Z", "-not_after", "20491231235959Z", "-extfile", "openssl.cnf", "-extensions", "intermediate", "-out", "intermediate.pem"],
            ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "leaf.key"],
            ["req", "-new", "-key", "leaf.key", "-subj", "/CN=example.com", "-config", "openssl.cnf", "-out", "leaf.csr"],
            ["x509", "-req", "-in", "leaf.csr", "-CA", "intermediate.pem", "-CAkey", "intermediate.key", "-set_serial", "7", "-sha256",
             "-not_before", "19700101000000Z", "-not_after", "20500101000000Z", "-extfile", "openssl.cnf", "-extensions", "leaf", "-out", "leaf.pem"],
            ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", "rsa.key"],
            ["req", "-new", "-key", "rsa.key", "-subj", "/CN=RSA Leaf", "-config", "openssl.cnf", "-out", "rsa-leaf.csr"],
            ["x509", "-req", "-in", "rsa-leaf.csr", "-CA", "intermediate.pem", "-CAkey", "intermediate.key", "-set_serial", "123456789", "-sha256",
             "-days", "30", "-extfile", "openssl.cnf", "-extensions", "leaf", "-out", "rsa-leaf.pem"],
            ["req", "-x509", "-new", "-key", "rsa.key", "-subj", "/CN=RSA Root", "-sha512", "-days", "30", "-config", "openssl.cnf",
             "-extensions", "rsa", "-out", "rsa-root.pem"],
            // RSASSA-PSS: a leaf the RSA root signs with PSS (SHA-256, salt 32), and a root whose key is id-RSASSA-PSS
            // with parameters (SHA-384, MGF1-SHA-384, salt 48), self-signed with them.
            ["x509", "-req", "-in", "rsa-leaf.csr", "-CA", "rsa-root.pem", "-CAkey", "rsa.key", "-set_serial", "17", "-sha256",
             "-sigopt", "rsa_padding_mode:pss", "-sigopt", "rsa_pss_saltlen:32", "-days", "30", "-extfile", "openssl.cnf",
             "-extensions", "leaf", "-out", "pss-leaf.pem"],
            ["genpkey", "-algorithm", "RSA-PSS", "-pkeyopt", "rsa_keygen_bits:2048", "-pkeyopt", "rsa_pss_keygen_md:sha384",
             "-pkeyopt", "rsa_pss_keygen_mgf1_md:sha384", "-pkeyopt", "rsa_pss_keygen_saltlen:48", "-out", "pss.key"],
            ["req", "-x509", "-new", "-key", "pss.key", "-subj", "/CN=PSS Root", "-sha384", "-sigopt", "rsa_pss_saltlen:48",
             "-days", "30", "-config", "openssl.cnf", "-extensions", "rsa", "-out", "pss-root.pem"],
        ]
        for step in steps {
            guard (try? ExternalTool.output(openssl, step, in: directory)) != nil else { return nil }
        }
        for name in ["root", "intermediate", "leaf", "rsa-leaf", "rsa-root", "pss-leaf", "pss-root"] {
            files[name] = directory.appendingPathComponent("\(name).pem")
        }
        isMade = true
    }

    func der(_ name: String) throws -> [UInt8] {
        let text = try String(contentsOf: files[name]!, encoding: .utf8)
        return try #require(try X509Certificate.decodePEM(text).first)
    }

    func remove() { folder.remove() }
}

/// OpenSSL's view of a certificate, from its `x509` subcommand's output.
struct OpenSSLFields {
    var serialHex = ""
    var notBefore: Date?
    var notAfter: Date?
    var signatureAlgorithm = ""
    var curve: String?
    var subjectPublicKeyInfo: [UInt8] = []
    var basicConstraints: String?
    var keyUsage: String?
    var extendedKeyUsage: String?
    var subjectRFC2253 = ""

    init?(pem: String, openssl: String, scratch: URL) {
        let file = scratch.appendingPathComponent("certificate-\(UUID().uuidString).pem")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? pem.write(to: file, atomically: true, encoding: .utf8)) != nil,
              let output = try? ExternalTool.output(openssl, ["x509", "-in", file.path, "-noout", "-serial", "-startdate", "-enddate", "-subject", "-nameopt", "RFC2253,-esc_msb,utf8",
                                                              "-text", "-certopt", "no_header,no_version,no_serial,no_issuer,no_validity,no_subject,no_sigdump,no_aux"]),
              let key = try? ExternalTool.output(openssl, ["x509", "-in", file.path, "-noout", "-pubkey"]) else { return nil }
        let text = String(decoding: output, as: UTF8.self)
        let lines = text.components(separatedBy: "\n")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "MMM d HH:mm:ss yyyy zzz"
        func date(_ value: String) -> Date? {
            formatter.date(from: value.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " "))
        }
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let next = index + 1 < lines.count ? lines[index + 1].trimmingCharacters(in: .whitespaces) : ""
            if line.hasPrefix("serial=") { serialHex = String(line.dropFirst(7)) }
            if line.hasPrefix("notBefore=") { notBefore = date(String(line.dropFirst(10))) }
            if line.hasPrefix("notAfter=") { notAfter = date(String(line.dropFirst(9))) }
            if line.hasPrefix("subject=") { subjectRFC2253 = String(line.dropFirst(8)) }
            if trimmed.hasPrefix("Signature Algorithm:") && signatureAlgorithm.isEmpty {
                signatureAlgorithm = trimmed.dropFirst("Signature Algorithm:".count).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.hasPrefix("ASN1 OID:") { curve = trimmed.dropFirst("ASN1 OID:".count).trimmingCharacters(in: .whitespaces) }
            if trimmed.hasPrefix("X509v3 Basic Constraints") { basicConstraints = next }
            if trimmed.hasPrefix("X509v3 Key Usage") { keyUsage = next }
            if trimmed.hasPrefix("X509v3 Extended Key Usage") { extendedKeyUsage = next }
        }
        let keyText = String(decoding: key, as: UTF8.self)
        let base64 = keyText.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
        subjectPublicKeyInfo = [UInt8](Data(base64Encoded: base64) ?? Data())
    }
}

/// OpenSSL's short names for the algorithms and curves the tests meet.
let opensslNames: [ASN1ObjectIdentifier: [String]] = [
    .ecdsaWithSHA256: ["ecdsa-with-SHA256"], .ecdsaWithSHA384: ["ecdsa-with-SHA384"], .ecdsaWithSHA512: ["ecdsa-with-SHA512"],
    .sha1WithRSAEncryption: ["sha1WithRSAEncryption"], .sha256WithRSAEncryption: ["sha256WithRSAEncryption"],
    .sha384WithRSAEncryption: ["sha384WithRSAEncryption"], .sha512WithRSAEncryption: ["sha512WithRSAEncryption"],
    .rsassaPSS: ["rsassaPss", "RSASSA-PSS"], .ed25519: ["ED25519"],
    .prime256v1: ["prime256v1"], .secp384r1: ["secp384r1"], .secp521r1: ["secp521r1"],
]

/// OpenSSL's names for the key usage bits, in bit order.
let keyUsageNames = ["Digital Signature", "Non Repudiation", "Key Encipherment", "Data Encipherment", "Key Agreement",
                     "Certificate Sign", "CRL Sign", "Encipher Only", "Decipher Only"]

/// OpenSSL's names for extended key usages.
let extendedKeyUsageNames: [ASN1ObjectIdentifier: String] = [
    .serverAuthentication: "TLS Web Server Authentication", .clientAuthentication: "TLS Web Client Authentication",
    .codeSigning: "Code Signing", .emailProtection: "E-mail Protection", .timeStamping: "Time Stamping", .ocspSigning: "OCSP Signing",
]

#if canImport(Security)
/// Security's algorithm for verifying a certificate signature, or nil for ones it can't (or the tests don't) check.
func securityAlgorithm(_ identifier: ASN1ObjectIdentifier) -> SecKeyAlgorithm? {
    switch identifier {
    case .ecdsaWithSHA256: .ecdsaSignatureMessageX962SHA256
    case .ecdsaWithSHA384: .ecdsaSignatureMessageX962SHA384
    case .ecdsaWithSHA512: .ecdsaSignatureMessageX962SHA512
    case .sha1WithRSAEncryption: .rsaSignatureMessagePKCS1v15SHA1
    case .sha256WithRSAEncryption: .rsaSignatureMessagePKCS1v15SHA256
    case .sha384WithRSAEncryption: .rsaSignatureMessagePKCS1v15SHA384
    case .sha512WithRSAEncryption: .rsaSignatureMessagePKCS1v15SHA512
    default: nil
    }
}

/// A Security key from a parsed certificate's public key bytes, for an EC (X9.63) or RSA (PKCS #1) key.
func securityKey(_ certificate: borrowing X509Certificate) -> SecKey? {
    let type: CFString
    if certificate.publicKeyAlgorithm == .ecPublicKey { type = kSecAttrKeyTypeECSECPrimeRandom }
    else if certificate.publicKeyAlgorithm == .rsaEncryption { type = kSecAttrKeyTypeRSA }
    else { return nil }
    let bytes = [UInt8](copying: certificate.publicKey)
    let attributes = [kSecAttrKeyType: type, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
    return SecKeyCreateWithData(Data(bytes) as CFData, attributes, nil)
}

/// Whether `certificate`'s signature verifies with `issuer`'s parsed key; nil if the algorithm isn't one Security
/// checks here.
func verifies(_ certificate: borrowing X509Certificate, issuedBy issuer: borrowing X509Certificate) -> Bool? {
    guard let algorithm = securityAlgorithm(certificate.signatureAlgorithm), let key = securityKey(issuer) else { return nil }
    let tbs = Data([UInt8](copying: certificate.tbsCertificate))
    let signature = Data([UInt8](copying: certificate.signature))
    return SecKeyVerifySignature(key, algorithm, tbs as CFData, signature as CFData, nil)
}
#else
/// Whether `certificate`'s signature verifies with `issuer`'s key. Without Security (Linux), BytesCrypto's own
/// `isSigned(by:)`: no second opinion, but the expected answers (OpenSSL's chains, the wrong issuer) still hold. Nil
/// where the Security form is nil (other algorithms).
func verifies(_ certificate: borrowing X509Certificate, issuedBy issuer: borrowing X509Certificate) -> Bool? {
    let checked: [ASN1ObjectIdentifier] = [
        .ecdsaWithSHA256, .ecdsaWithSHA384, .ecdsaWithSHA512,
        .sha1WithRSAEncryption, .sha256WithRSAEncryption, .sha384WithRSAEncryption, .sha512WithRSAEncryption,
    ]
    guard checked.contains(certificate.signatureAlgorithm) else { return nil }
    return certificate.isSigned(by: issuer)
}
#endif

/// Checks every field of `der` against OpenSSL's output and (on Apple's platforms) Security's parse of the same
/// certificate.
func crossCheck(_ der: [UInt8], label: String, openssl: String, scratch: URL) throws {
    let certificate = try X509Certificate(derEncoded: der.span.bytes)
    #expect([UInt8](copying: certificate.der) == der)
    let base64 = Data(der).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    let pem = "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
    let fields = try #require(OpenSSLFields(pem: pem, openssl: openssl, scratch: scratch), "\(label): openssl x509 failed")
    #if canImport(Security)
    try crossCheckWithSecurity(certificate, der: der, label: label)
    #endif

    // Serial number: OpenSSL prints the magnitude's hex.
    let serial = [UInt8](copying: certificate.serialNumber)
    let serialHex = serial.drop { $0 == 0 }.map { String(format: "%02X", $0) }.joined()
    #expect(serialHex == fields.serialHex || (serialHex.isEmpty && fields.serialHex == "00"), "\(label): serial \(serialHex) vs \(fields.serialHex)")

    // Validity.
    #expect(fields.notBefore?.timeIntervalSince1970 == TimeInterval(certificate.notBefore.secondsSince1970), "\(label): notBefore \(certificate.notBefore)")
    #expect(fields.notAfter?.timeIntervalSince1970 == TimeInterval(certificate.notAfter.secondsSince1970), "\(label): notAfter \(certificate.notAfter)")

    // Algorithms and the key.
    if let names = opensslNames[certificate.signatureAlgorithm] {
        #expect(names.contains(fields.signatureAlgorithm), "\(label): \(certificate.signatureAlgorithm) vs \(fields.signatureAlgorithm)")
    } else {
        Issue.record("\(label): unexpected signature algorithm \(certificate.signatureAlgorithm) (\(fields.signatureAlgorithm))")
    }
    #expect([UInt8](copying: certificate.subjectPublicKeyInfo) == fields.subjectPublicKeyInfo, "\(label): SubjectPublicKeyInfo")
    if certificate.publicKeyAlgorithm == .ecPublicKey {
        let curve = certificate.namedCurve
        #expect(curve.flatMap { opensslNames[$0] }?.contains(fields.curve ?? "") == true,
                "\(label): curve \(curve?.description ?? "none") vs \(fields.curve ?? "none")")
        #expect(certificate.publicKey.byteCount > 0 && certificate.publicKey.byte(at: 0) == 0x04, "\(label): uncompressed point")
    } else {
        #expect(certificate.namedCurve == nil)
    }
    // Names: the common name in OpenSSL's RFC 2253 subject.
    if let name = certificate.subject.commonName {
        #expect(fields.subjectRFC2253.contains("CN=" + name.replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "+", with: "\\+")),
                "\(label): \(name) in \(fields.subjectRFC2253)")
    }
    var attributeCount = 0
    var attributes = certificate.subject.attributes
    while let attribute = attributes.next() {
        attributeCount += 1
        _ = attribute.type.description
    }
    #expect(attributeCount > 0 || fields.subjectRFC2253.isEmpty, "\(label): subject attributes")

    // Extensions.
    if let constraints = certificate.basicConstraints {
        var expected = constraints.isCertificateAuthority ? "CA:TRUE" : "CA:FALSE"
        if let length = constraints.pathLengthConstraint { expected += ", pathlen:\(length)" }
        #expect(fields.basicConstraints == expected, "\(label): basic constraints \(expected) vs \(fields.basicConstraints ?? "none")")
    } else {
        #expect(fields.basicConstraints == nil, "\(label): basic constraints")
    }
    if let usage = certificate.keyUsage {
        let names = keyUsageNames.enumerated().filter { usage.rawValue & (1 << $0.offset) != 0 }.map(\.element)
        #expect(fields.keyUsage == names.joined(separator: ", "), "\(label): key usage \(names) vs \(fields.keyUsage ?? "none")")
    } else {
        #expect(fields.keyUsage == nil, "\(label): key usage")
    }
    if var usages = certificate.extendedKeyUsage {
        var names: [String] = []
        while let usage = usages.next() {
            names.append(extendedKeyUsageNames[usage] ?? usage.description)
        }
        #expect(fields.extendedKeyUsage == names.joined(separator: ", "), "\(label): extended key usage \(names) vs \(fields.extendedKeyUsage ?? "none")")
    } else {
        #expect(fields.extendedKeyUsage == nil, "\(label): extended key usage")
    }
    var extensionCount = 0
    var extensions = certificate.extensions
    while let item = extensions.next() {
        extensionCount += 1
        #expect(certificate.extension(item.identifier)?.value.byteCount == item.value.byteCount)
    }
    #expect(certificate.version == 3 || extensionCount == 0)

    // Self-signed roots: the signature verifies with the certificate's own key.
    if certificate.isSelfIssued, let verified = verifies(certificate, issuedBy: certificate) {
        #expect(verified, "\(label): self-signature")
    }
}

#if canImport(Security)
/// `crossCheck`'s Security half: the serial number, validity, public key, and common name as Security reads `der`.
func crossCheckWithSecurity(_ certificate: borrowing X509Certificate, der: [UInt8], label: String) throws {
    let secCertificate = try #require(SecCertificateCreateWithData(nil, Data(der) as CFData), "\(label): Security rejects it")
    // Serial number: Security returns the contents.
    #expect(Data([UInt8](copying: certificate.serialNumber)) == SecCertificateCopySerialNumberData(secCertificate, nil) as Data?, "\(label): serial")
    #expect(SecCertificateCopyNotValidBeforeDate(secCertificate).map { ($0 as Date).timeIntervalSince1970 } == TimeInterval(certificate.notBefore.secondsSince1970))
    #expect(SecCertificateCopyNotValidAfterDate(secCertificate).map { ($0 as Date).timeIntervalSince1970 } == TimeInterval(certificate.notAfter.secondsSince1970))
    if let key = SecCertificateCopyKey(secCertificate), let external = SecKeyCopyExternalRepresentation(key, nil) {
        #expect([UInt8](copying: certificate.publicKey) == [UInt8](external as Data), "\(label): public key")
    }
    var commonName: CFString?
    SecCertificateCopyCommonName(secCertificate, &commonName)
    #expect(certificate.subject.commonName == commonName as String?, "\(label): common name")
}
#endif

@Suite struct X509Tests {
    /// Every system root parses, and over 100 are self-signed (by Security, with the parsed key); one root of each
    /// kind (`systemRootSample`) is checked field by field against OpenSSL and Security. `X509BulkTests` checks every
    /// root against them.
    @Test(.enabled(if: systemRootsPEM != nil && opensslPath != nil)) func systemRootCertificates() throws {
        let roots = try X509Certificate.decodePEM(#require(systemRootsPEM))
        #expect(roots.count > 100)
        var selfSigned = 0
        for (index, der) in roots.enumerated() {
            do {
                let certificate = try X509Certificate(derEncoded: der.span.bytes)
                if certificate.isSelfIssued, verifies(certificate, issuedBy: certificate) == true { selfSigned += 1 }
            } catch {
                Issue.record("root \(index): \(error)")
            }
        }
        #expect(selfSigned > 100)
        try Self.crossCheckRoots(systemRootSample)
    }

    /// Apple Root CA - G3's fields: a root Apple's platforms have, and Mozilla's bundle doesn't.
    @Test(.enabled(if: systemRoot(named: "Apple Root CA - G3") != nil, "needs Apple's roots")) func appleRootCAG3() throws {
        try Self.checkAppleRootCAG3(X509Certificate.decodePEM(#require(systemRootsPEM)))
    }

    /// Each root against OpenSSL's and Security's reading of it (`crossCheck`), returning how many are self-signed.
    @discardableResult
    static func crossCheckRoots(_ roots: [[UInt8]]) throws -> Int {
        let directory = try TemporaryDirectory(prefix: "bytes-x509-roots")
        defer { directory.remove() }
        let scratch = directory.url
        var selfSigned = 0
        for (index, der) in roots.enumerated() {
            let label = "root \(index)"
            do {
                try crossCheck(der, label: label, openssl: opensslPath!, scratch: scratch)
                let certificate = try X509Certificate(derEncoded: der.span.bytes)
                if certificate.isSelfIssued, verifies(certificate, issuedBy: certificate) == true { selfSigned += 1 }
            } catch {
                Issue.record("\(label): \(error)")
            }
        }
        return selfSigned
    }

    /// Apple Root CA - G3's fields.
    static func checkAppleRootCAG3(_ roots: [[UInt8]]) throws {
        // Apple Root CA - G3: ECDSA with SHA-384 on P-384.
        let g3 = roots.first { der in (try? X509Certificate(derEncoded: der.span.bytes))?.subject.commonName == "Apple Root CA - G3" }
        let g3Bytes = try #require(g3)
        let certificate = try X509Certificate(derEncoded: g3Bytes.span.bytes)
        #expect(certificate.signatureAlgorithm == .ecdsaWithSHA384)
        #expect(certificate.namedCurve == .secp384r1)
        #expect(certificate.publicKey.byteCount == 97)
        #expect(certificate.basicConstraints == X509BasicConstraints(isCertificateAuthority: true, pathLengthConstraint: nil))
        #expect(certificate.keyUsage == [.keyCertSign, .cRLSign])
        #expect(certificate.subject.first(.organizationName)?.string == "Apple Inc.")
    }

    @Test(.enabled(if: xcodeArchiveChainPEM != nil)) func xcodeArchiveChain() throws {
        let chain = try X509Certificate.decodePEM(#require(xcodeArchiveChainPEM))
        try #require(chain.count == 3)
        let leafDER = chain[0], intermediateDER = chain[1], rootDER = chain[2]
        let leaf = try X509Certificate(derEncoded: leafDER.span.bytes)
        let intermediate = try X509Certificate(derEncoded: intermediateDER.span.bytes)
        let root = try X509Certificate(derEncoded: rootDER.span.bytes)
        // Each is issued by the next: names match byte for byte, and signatures verify with the parsed keys.
        let leafIssuedByIntermediate = leaf.issuer.der.bytesEqual(intermediate.subject.der)
        #expect(leafIssuedByIntermediate)
        let intermediateIssuedByRoot = intermediate.issuer.der.bytesEqual(root.subject.der)
        #expect(intermediateIssuedByRoot)
        let rootSelfIssued = root.isSelfIssued
        #expect(rootSelfIssued)
        #expect(verifies(leaf, issuedBy: intermediate) == true)
        #expect(verifies(intermediate, issuedBy: root) == true)
        #expect(verifies(root, issuedBy: root) == true)
        #expect(root.subject.commonName == "Apple Root CA - G3")
        #expect(intermediate.basicConstraints?.isCertificateAuthority == true)
        #expect(leaf.basicConstraints?.isCertificateAuthority != true)
        #expect(leaf.namedCurve != nil)
        // The root is the system's.
        if let roots = systemRootsPEM.flatMap({ try? X509Certificate.decodePEM($0) }) {
            #expect(roots.contains(chain[2]))
        }
        if let openssl = opensslPath {
            let directory = try TemporaryDirectory(prefix: "bytes-x509-xcode")
            defer { directory.remove() }
            let scratch = directory.url
            for (index, der) in chain.enumerated() {
                try crossCheck(der, label: "Xcode chain \(index)", openssl: openssl, scratch: scratch)
            }
        }
    }

    @Test(.enabled(if: opensslMakesCertificates, "needs OpenSSL 3.4 or later")) func generatedCertificates() throws {
        let generated = try #require(GeneratedCertificates(), "openssl couldn't make the test certificates")
        defer { generated.remove() }
        for name in generated.files.keys.sorted() {
            try crossCheck(generated.der(name), label: name, openssl: opensslPath!, scratch: generated.directory)
        }
        let rootDER = try generated.der("root"), intermediateDER = try generated.der("intermediate"), leafDER = try generated.der("leaf")
        let rsaLeafDER = try generated.der("rsa-leaf"), rsaRootDER = try generated.der("rsa-root")
        let root = try X509Certificate(derEncoded: rootDER.span.bytes)
        let intermediate = try X509Certificate(derEncoded: intermediateDER.span.bytes)
        let leaf = try X509Certificate(derEncoded: leafDER.span.bytes)
        let rsaLeaf = try X509Certificate(derEncoded: rsaLeafDER.span.bytes)
        let rsaRoot = try X509Certificate(derEncoded: rsaRootDER.span.bytes)

        #expect(root.version == 3)
        #expect(root.subject.commonName == "Bytes Tëst Root ✓")
        #expect(root.subject.first(.countryName)?.string == "US")
        #expect(root.subject.first(.countryName)?.valueTag == .printableString)
        #expect(root.signatureAlgorithm == .ecdsaWithSHA384 && root.signatureAlgorithmParameters == nil)
        #expect(root.namedCurve == .secp384r1 && root.publicKey.byteCount == 97)
        #expect([UInt8](copying: root.serialNumber) == hex("00ff00112233445566778899aabbccddeeff00"))
        #expect(root.notBefore == X509Time(year: 2026, month: 1, day: 1, hour: 0, minute: 0, second: 0))
        // 2052: a GeneralizedTime, on a leap day.
        #expect(root.notAfter == X509Time(year: 2052, month: 2, day: 29, hour: 23, minute: 59, second: 59))
        #expect(root.basicConstraints == X509BasicConstraints(isCertificateAuthority: true, pathLengthConstraint: 1))
        #expect(root.keyUsage == [.keyCertSign, .cRLSign])
        let rootHasExtendedKeyUsage = root.extendedKeyUsage != nil
        #expect(!rootHasExtendedKeyUsage)
        #expect(root.extension(.subjectKeyIdentifier)?.isCritical == false)
        #expect(root.extension(.basicConstraints)?.isCritical == true)
        let rootSelfIssued = root.isSelfIssued
        #expect(rootSelfIssued)

        #expect([UInt8](copying: intermediate.serialNumber) == [0x00, 0x80])
        #expect(intermediate.notAfter == X509Time(year: 2049, month: 12, day: 31, hour: 23, minute: 59, second: 59))
        #expect(intermediate.subject.first(.organizationalUnitName)?.string == "Signing")
        #expect(intermediate.basicConstraints == X509BasicConstraints(isCertificateAuthority: true, pathLengthConstraint: 0))
        #expect(intermediate.keyUsage == [.digitalSignature, .keyCertSign, .cRLSign])
        let appleUsage = try ASN1ObjectIdentifier("1.2.840.113635.100.4.13")
        if var purposes = intermediate.extendedKeyUsage {
            #expect(purposes.next() == .codeSigning)
            #expect(purposes.next() == appleUsage)
            #expect(purposes.next() == nil)
        } else {
            Issue.record("intermediate: no extended key usage")
        }
        let intermediateIssuedByRoot = intermediate.issuer.der.bytesEqual(root.subject.der)
        #expect(intermediateIssuedByRoot)
        let intermediateSelfIssued = intermediate.isSelfIssued
        #expect(!intermediateSelfIssued)
        #expect(verifies(intermediate, issuedBy: root) == true)

        #expect(leaf.notBefore.secondsSince1970 == 0)
        #expect(leaf.notAfter == X509Time(year: 2050, month: 1, day: 1, hour: 0, minute: 0, second: 0))
        #expect(leaf.basicConstraints == X509BasicConstraints(isCertificateAuthority: false, pathLengthConstraint: nil))
        #expect(leaf.keyUsage == [.digitalSignature, .keyAgreement, .decipherOnly])
        if let leafPurposes = leaf.extendedKeyUsage {
            #expect(leafPurposes.contains(.serverAuthentication) && leafPurposes.contains(.timeStamping) && !leafPurposes.contains(.emailProtection))
        } else {
            Issue.record("leaf: no extended key usage")
        }
        let customIdentifier = try ASN1ObjectIdentifier("1.2.3.4.5.6.7")
        if let custom = leaf.extension(customIdentifier) {
            let customIsCritical = custom.isCritical
            #expect(!customIsCritical)
            #expect([UInt8](copying: custom.value) == [0x0C, 0x0C] + Array("custom value".utf8))
        } else {
            Issue.record("leaf: no custom extension")
        }
        let hasAlternativeName = leaf.extension(.subjectAlternativeName) != nil
        #expect(hasAlternativeName)
        let hasPolicies = leaf.extension(.certificatePolicies) != nil
        #expect(!hasPolicies)
        #expect(verifies(leaf, issuedBy: intermediate) == true)
        #expect(verifies(leaf, issuedBy: root) == false)

        #expect(rsaLeaf.publicKeyAlgorithm == .rsaEncryption)
        #expect(bytes(rsaLeaf.publicKeyParameters) == [0x05, 0x00])
        #expect(rsaLeaf.signatureAlgorithm == .ecdsaWithSHA256)
        #expect(verifies(rsaLeaf, issuedBy: intermediate) == true)
        #expect(rsaRoot.signatureAlgorithm == .sha512WithRSAEncryption)
        #expect(bytes(rsaRoot.signatureAlgorithmParameters) == [0x05, 0x00])
        #expect(rsaRoot.basicConstraints == X509BasicConstraints(isCertificateAuthority: true, pathLengthConstraint: nil))
        #expect(rsaRoot.keyUsage == [.digitalSignature, .nonRepudiation, .keyEncipherment, .dataEncipherment])
        #expect(verifies(rsaRoot, issuedBy: rsaRoot) == true)

        // RSASSA-PSS, as OpenSSL signs it: a leaf the RSA root signed with PSS, and a root whose key is id-RSASSA-PSS
        // with parameters, which then sign nothing else.
        let pssLeafDER = try generated.der("pss-leaf"), pssRootDER = try generated.der("pss-root")
        let pssLeaf = try X509Certificate(derEncoded: pssLeafDER.span.bytes)
        let pssRoot = try X509Certificate(derEncoded: pssRootDER.span.bytes)
        #expect(pssLeaf.signatureAlgorithm == .rsassaPSS)
        let pssLeafSigned = pssLeaf.isSigned(by: rsaRoot), pssLeafByIntermediate = pssLeaf.isSigned(by: intermediate)
        #expect(pssLeafSigned)
        #expect(!pssLeafByIntermediate)
        #expect(pssRoot.publicKeyAlgorithm == .rsassaPSS)
        let pssRootKey = try RSA.PublicKey(certificate: pssRoot)
        #expect(pssRootKey.isPSSOnly)
        #expect(pssRootKey.pssParameters == RSA.PSSParameters(digestAlgorithm: .sha384, saltByteCount: 48))
        let pssRootSigned = pssRoot.isSigned(by: pssRoot), rsaRootByPSSKey = rsaRoot.isSigned(by: pssRoot)
        #expect(pssRootSigned)
        #expect(!rsaRootByPSSKey)
    }

    /// Every prefix of real certificates throws; random byte flips throw or parse, and whatever parses can be read
    /// in full. Nothing traps.
    @Test(.enabled(if: opensslMakesCertificates || systemRootsPEM != nil || xcodeArchiveChainPEM != nil,
                   "needs certificates: OpenSSL 3.4 or later, the system roots, or the Xcode archive"))
    func truncationsAndFlips() throws {
        var samples: [[UInt8]] = []
        if opensslMakesCertificates, let generated = GeneratedCertificates() {
            defer { generated.remove() }
            for name in generated.files.keys.sorted() {
                try samples.append(generated.der(name))
            }
        }
        if let roots = systemRootsPEM.flatMap({ try? X509Certificate.decodePEM($0) }) { samples += roots.prefix(8) }
        if let chain = xcodeArchiveChainPEM.flatMap({ try? X509Certificate.decodePEM($0) }) { samples += chain }
        try #require(!samples.isEmpty, "no certificates to mutate (needs openssl, the system roots, or the Xcode archive)")
        var rng = SplitMix64(seed: 5280)
        var parsedAfterFlip = 0
        for sample in samples {
            _ = try X509Certificate(derEncoded: sample.span.bytes)
            for length in 0..<sample.count {
                #expect(throws: LocatedBytesError.self) { _ = try X509Certificate(locating: sample.span.bytes.extracting(0..<length)) }
            }
            // Located where the extra byte starts.
            #expect(throws: LocatedBytesError(.trailingData, byteOffset: sample.count)) {
                _ = try X509Certificate(locating: (sample + [0]).span.bytes)
            }
            #expect(throws: BytesError.trailingData) { _ = try X509Certificate(derEncoded: (sample + [0]).span.bytes) }
            for _ in 0..<2_000 {
                var mutated = sample
                for _ in 0..<Int.random(in: 1...3, using: &rng) {
                    let index = Int.random(in: 0..<mutated.count, using: &rng)
                    // Half the time a single bit, otherwise any byte; lengths and tags are early, so bias toward them.
                    let position = Bool.random(using: &rng) ? index : index % min(mutated.count, 64)
                    if Bool.random(using: &rng) {
                        mutated[position] ^= 1 << UInt8.random(in: 0...7, using: &rng)
                    } else {
                        mutated[position] = UInt8.random(in: 0...255, using: &rng)
                    }
                }
                if let certificate = try? X509Certificate(derEncoded: mutated.span.bytes) {
                    parsedAfterFlip += 1
                    exercise(certificate)
                }
            }
        }
        #expect(parsedAfterFlip > 0)
    }

    @Test func strictDER() throws {
        func element(_ bytes: [UInt8]) throws(BytesError) -> ASN1Element {
            var reader = AlignedBytesReader(bytes.span.bytes)
            return try reader.readASN1Element()
        }
        #expect(try element([0x04, 0x02, 0xAA, 0xBB]) == ASN1Element(tag: .octetString, range: 0..<4, contents: 2..<4))
        #expect(try element([0x30, 0x81, 0x80] + [UInt8](repeating: 0, count: 128)).contents == 3..<131)
        #expect(try element([0x04, 0x82, 0x01, 0x00] + [UInt8](repeating: 0, count: 256)).contents == 4..<260)
        #expect(throws: BytesError.invalidValue) { _ = try element([0x30, 0x80, 0x00, 0x00]) } // Indefinite.
        #expect(throws: BytesError.invalidValue) { _ = try element([0x04, 0x81, 0x05, 1, 2, 3, 4, 5]) } // Long form below 128.
        #expect(throws: BytesError.invalidValue) { _ = try element([0x04, 0x82, 0x00, 0x80] + [UInt8](repeating: 0, count: 128)) } // Leading zero.
        #expect(throws: BytesError.invalidValue) { _ = try element([0x04, 0x85, 0, 0, 0, 0, 1, 0]) } // Five length bytes.
        #expect(throws: BytesError.invalidValue) { _ = try element([0x1F, 0x81, 0x00, 0x00]) } // High tag number.
        #expect(throws: BytesError.insufficientData) { _ = try element([0x04, 0x03, 1, 2]) }
        #expect(throws: BytesError.insufficientData) { _ = try element([0x04, 0x82, 0x01]) }
        #expect(throws: BytesError.insufficientData) { _ = try element([0x04]) }
        #expect(throws: BytesError.insufficientData) { _ = try element([0x04, 0x84, 0xFF, 0xFF, 0xFF, 0xFF]) }
        var reader = AlignedBytesReader([UInt8]([0x02, 0x01, 0x05]).span.bytes)
        #expect(throws: BytesError.mismatch) { _ = try reader.readASN1Element(.octetString) }
        #expect(reader.byteOffset == 0)
        #expect(try reader.readASN1Element(.integer).contents == 2..<3)

        // Times.
        func time(_ text: String, _ tag: ASN1Tag) throws(BytesError) -> X509Time {
            try X509Time(contents: Array(text.utf8).span.bytes, tag: tag)
        }
        #expect(try time("491231235959Z", .utcTime) == X509Time(year: 2049, month: 12, day: 31, hour: 23, minute: 59, second: 59))
        #expect(try time("500101000000Z", .utcTime).year == 1950)
        #expect(try time("20000229000000Z", .generalizedTime).secondsSince1970 == 951_782_400)
        #expect(try time("19691231235959Z", .generalizedTime).secondsSince1970 == -1)
        for (text, tag) in [("4912312359Z", ASN1Tag.utcTime), ("491231235959", .utcTime), ("491231235959+0000", .utcTime),
                            ("20491231235959.5Z", .generalizedTime), ("21000229000000Z", .generalizedTime), ("20491301000000Z", .generalizedTime),
                            ("20490431000000Z", .generalizedTime), ("20491231240000Z", .generalizedTime), ("2049123123595AZ", .generalizedTime),
                            ("491231235959Z", .generalizedTime), ("20491231235959Z", .octetString), ("20491231235960Z", .generalizedTime)] {
            #expect(throws: BytesError.invalidValue, "\(text)") { _ = try time(text, tag) }
        }

        // Object identifiers.
        let ecdsa = try ASN1ObjectIdentifier("1.2.840.10045.4.3.2")
        #expect(ecdsa == .ecdsaWithSHA256)
        #expect(ecdsa.description == "1.2.840.10045.4.3.2")
        #expect([UInt8](copying: ecdsa.contents) == [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
        #expect(try ASN1ObjectIdentifier("2.999.18446744073709551615").description == "2.999.18446744073709551615")
        #expect(ASN1ObjectIdentifier.secp384r1.description == "1.3.132.0.34")
        #expect(Set([ASN1ObjectIdentifier.prime256v1, .prime256v1, .secp384r1]).count == 2)
        for bad in ["", "1", "3.1", "1.40", "1..2", "1.2.a", " 1.2"] {
            #expect(throws: BytesError.invalidValue, "\(bad)") { _ = try ASN1ObjectIdentifier(bad) }
        }
        for bad: [UInt8] in [[], [0x2A, 0x80, 0x01], [0x2A, 0x86], [UInt8](repeating: 0x01, count: 64)] {
            #expect(throws: BytesError.invalidValue) { _ = try ASN1ObjectIdentifier(contents: bad.span.bytes) }
        }
    }

    /// DER lengths as an integer encoding: every length form round-trips, and every byte string of up to 3 bytes (and
    /// random longer ones) decodes as the previous hand-written header parser did.
    @Test func derLengths() throws {
        for value: UInt64 in [0, 1, 127, 128, 255, 256, 0xFFFF, 0x1_0000, 0xFF_FFFF, 0x100_0000, 0xFFFF_FFFF] {
            var bytes = [UInt8](repeating: 0xEE, count: 8)
            var span = bytes.mutableSpan
            var writer = AlignedBytesWriter(MutableRawSpan(mutating: &span))
            try writer.write(value, as: .der)
            let count = writer.byteOffset
            #expect(count == DERLength().byteCount(of: value))
            var reader = AlignedBytesReader(bytes.span.bytes.extracting(0..<count))
            #expect(try reader.read(.der) == value && reader.isAtEnd, "\(value)")
        }
        #expect(DERLength().byteCount(of: 0x1_0000_0000) == nil)

        /// The length bytes' meaning as the header parser read them before `DERLength`: the value and byte count, or
        /// the error.
        func reference(_ bytes: [UInt8]) -> Result<(UInt64, Int), BytesError> {
            guard let first = bytes.first else { return .failure(.insufficientData) }
            if first < 0x80 { return .success((UInt64(first), 1)) }
            let count = Int(first & 0x7F)
            guard count >= 1, count <= 4 else { return .failure(.invalidValue) }
            guard bytes.count - 1 >= count else { return .failure(.insufficientData) }
            var length = 0
            for index in 1...count {
                length = length << 8 | Int(bytes[index])
            }
            guard length >= 0x80, length >> (8 * (count - 1)) != 0 else { return .failure(.invalidValue) }
            return .success((UInt64(length), 1 + count))
        }
        func check(_ bytes: [UInt8]) {
            var reader = AlignedBytesReader(bytes.span.bytes)
            switch reference(bytes) {
            case let .success((value, count)):
                let decoded = try? reader.read(.der)
                #expect(decoded == value && reader.byteOffset == count, "\(bytes)")
            case let .failure(error):
                #expect(throws: error, "\(bytes)") { _ = try reader.read(.der) }
                #expect(reader.byteOffset == 0)
            }
        }
        check([])
        for a in 0...255 {
            check([UInt8(a)])
            for b in 0...255 {
                check([UInt8(a), UInt8(b)])
            }
        }
        for first: UInt8 in [0x81, 0x82, 0x83, 0x84, 0x85, 0xFF, 0x80] {
            for b in 0...255 {
                for c in [0, 1, 0x7F, 0x80, 0xFF] {
                    check([first, UInt8(b), UInt8(c)])
                }
            }
        }
        var rng = SplitMix64(seed: 690)
        for _ in 0..<20_000 {
            let first = UInt8.random(in: 0x80...0x86, using: &rng)
            check([first] + (0..<Int.random(in: 0...5, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
        }
    }

    /// `readASN1(_:)` gives the contents' reader; the closure form must read all of them and is atomic.
    @Test func readingElements() throws {
        let der: [UInt8] = [0x30, 0x06, 0x02, 0x01, 0x05, 0x04, 0x01, 0xAA, 0x05, 0x00]
        var reader = AlignedBytesReader(der.span.bytes)
        var contents = try reader.readASN1(.sequence)
        #expect(contents.span.byteCount == 6 && reader.byteOffset == 8)
        func integer(_ reader: inout AlignedBytesReader) throws(BytesError) -> UInt8 {
            try reader.readASN1Contents(.integer).load(fromByteOffset: 0, as: UInt8.self)
        }
        #expect(try integer(&contents) == 5)

        reader = AlignedBytesReader(der.span.bytes)
        let value = try reader.readASN1(.sequence) { sequence throws(BytesError) in
            let small = try integer(&sequence)
            _ = try sequence.readASN1Contents(.octetString)
            return small
        }
        #expect(value == 5 && reader.nextASN1Tag == .null)

        reader = AlignedBytesReader(der.span.bytes)
        // Contents left unread: trailing data, nothing consumed.
        #expect(throws: BytesError.trailingData) {
            try reader.readASN1(.sequence) { sequence throws(BytesError) in _ = try integer(&sequence) }
        }
        #expect(reader.byteOffset == 0)
        // A child running past its complete parent is malformed, not incomplete: invalidValue, nothing consumed.
        let overrun: [UInt8] = [0x30, 0x02, 0x02, 0x05, 0x01]
        var short = AlignedBytesReader(overrun.span.bytes)
        #expect(throws: BytesError.invalidValue) {
            try short.readASN1(.sequence) { sequence throws(BytesError) in _ = try integer(&sequence) }
        }
        #expect(short.byteOffset == 0)
        // The body's error, nothing consumed.
        #expect(throws: BytesError.mismatch) {
            try reader.readASN1(.sequence) { sequence throws(BytesError) in _ = try sequence.readASN1Contents(.octetString) }
        }
        #expect(reader.byteOffset == 0)
        #expect(throws: BytesError.mismatch) { _ = try reader.readASN1(.set) }
        #expect(reader.byteOffset == 0)
        // As a prefixed section: the identifier, then `read(sectionPrefixedBy: .der)`.
        _ = try reader.read(UInt8.self)
        var section = try reader.read(sectionPrefixedBy: .der)
        #expect(section.remainingByteCount == 6 && reader.byteOffset == 8)
        #expect(try integer(&section) == 5)
    }

    /// Certificates built by hand around one malformed field each, which must be rejected.
    @Test func rejectsMalformedFields() throws {
        func tlv(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
            let length: [UInt8] = if contents.count < 128 { [UInt8(contents.count)] }
            else if contents.count < 256 { [0x81, UInt8(contents.count)] }
            else { [0x82, UInt8(contents.count >> 8), UInt8(contents.count & 0xFF)] }
            return [tag] + length + contents
        }
        let algorithm = tlv(0x30, tlv(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        let name = tlv(0x30, tlv(0x31, tlv(0x30, tlv(0x06, [0x55, 0x04, 0x03]) + tlv(0x0C, Array("Test".utf8)))))
        let validity = tlv(0x30, tlv(0x17, Array("260101000000Z".utf8)) + tlv(0x17, Array("270101000000Z".utf8)))
        let key = tlv(0x30, tlv(0x30, tlv(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]) + tlv(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]))
            + tlv(0x03, [0x00, 0x04] + [UInt8](repeating: 1, count: 64)))
        func certificate(version: [UInt8] = tlv(0xA0, tlv(0x02, [0x02])), serial: [UInt8] = tlv(0x02, [0x01]), innerAlgorithm: [UInt8]? = nil,
                         validity: [UInt8] = validity, extensions: [[UInt8]] = [], signature: [UInt8] = tlv(0x03, [0x00, 0x30, 0x00])) -> [UInt8] {
            var tbs = version + serial + (innerAlgorithm ?? algorithm) + name + validity + name + key
            if !extensions.isEmpty { tbs += tlv(0xA3, tlv(0x30, extensions.flatMap(\.self))) }
            return tlv(0x30, tlv(0x30, tbs) + algorithm + signature)
        }
        func parses(_ der: [UInt8]) -> Bool { (try? X509Certificate(derEncoded: der.span.bytes)) != nil }
        let basic = tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x13]) + tlv(0x01, [0xFF]) + tlv(0x04, tlv(0x30, tlv(0x01, [0xFF]) + tlv(0x02, [0x03]))))
        let usage = tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x0F]) + tlv(0x04, tlv(0x03, [0x07, 0x80])))

        let good = certificate(extensions: [basic, usage])
        let parsed = try X509Certificate(derEncoded: good.span.bytes)
        #expect(parsed.basicConstraints == X509BasicConstraints(isCertificateAuthority: true, pathLengthConstraint: 3))
        #expect(parsed.keyUsage == .digitalSignature)
        #expect(parsed.subject.commonName == "Test")
        #expect(parses(certificate(version: []))) // v1, no extensions.
        #expect(!parses(certificate(version: tlv(0xA0, tlv(0x02, [0x00]))))) // v1 written out (the default).
        // Two defaults that are taken though they're written out: critical and cA, FALSE. They mean what leaving them out does, and one is still all there may be.
        func basicConstraints(critical: [UInt8] = [], _ contents: [UInt8]) -> [UInt8] {
            certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x13]) + critical + tlv(0x04, tlv(0x30, contents)))])
        }
        let isFalse = tlv(0x01, [0x00]), isTrue = tlv(0x01, [0xFF])
        let written = basicConstraints(critical: isFalse, isFalse + tlv(0x02, [0x00]))
        let parsedWritten = try X509Certificate(derEncoded: written.span.bytes)
        #expect(parsedWritten.basicConstraints == X509BasicConstraints(isCertificateAuthority: false, pathLengthConstraint: 0))
        #expect(parsedWritten.extension(.basicConstraints)?.isCritical == false)
        for (critical, contents) in [(isFalse, isTrue), (isTrue, isFalse)] {
            let der = basicConstraints(critical: critical, contents), certificate = try X509Certificate(derEncoded: der.span.bytes)
            #expect(certificate.extension(.basicConstraints)?.isCritical == (critical == isTrue) && certificate.basicConstraints?.isCertificateAuthority == (contents == isTrue))
        }
        for notBoolean in [tlv(0x01, [0x01]), tlv(0x01, []), tlv(0x01, [0, 0]), isFalse + isFalse, isFalse + isTrue] {
            #expect(!parses(basicConstraints(critical: notBoolean, isTrue)) && !parses(basicConstraints(notBoolean)))
        }
        #expect(parses(certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x13]) + tlv(0x04, tlv(0x30, [])))]))) // Neither: an end entity.

        #expect(!parses(certificate(version: [], extensions: [basic]))) // Extensions in v1.
        #expect(!parses(certificate(version: tlv(0xA0, tlv(0x02, [0x03]))))) // Version 4.
        #expect(!parses(certificate(version: tlv(0xA0, tlv(0x02, [0x00, 0x02]))))) // Non-minimal integer.
        #expect(!parses(certificate(serial: tlv(0x02, [])))) // Empty integer.
        #expect(!parses(certificate(serial: tlv(0x02, [0xFF, 0x80])))) // Non-minimal negative.
        #expect(!parses(certificate(innerAlgorithm: tlv(0x30, tlv(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x03]))))) // Mismatch.
        #expect(!parses(certificate(validity: tlv(0x30, tlv(0x17, Array("260101000000Z".utf8)))))) // One time.
        #expect(!parses(certificate(extensions: [basic, basic]))) // Duplicate.
        // At most 64 extensions (more took quadratic time before the signature was checked); duplicates found among all.
        func unknown(_ n: Int) -> [UInt8] { tlv(0x30, tlv(0x06, [0x2A, 0x03, UInt8(n)]) + tlv(0x04, [0x05, 0x00])) }
        #expect(parses(certificate(extensions: (0..<64).map(unknown))))
        #expect(!parses(certificate(extensions: (0..<65).map(unknown))))
        #expect(!parses(certificate(extensions: (0..<63).map(unknown) + [unknown(0)]))) // First and 64th.
        #expect(!parses(certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x13]) + tlv(0x01, [0x01]) + tlv(0x04, tlv(0x30, [])))]))) // BOOLEAN 01.
        #expect(!parses(certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x0F]) + tlv(0x04, tlv(0x03, [0x07, 0x81])))]))) // Padding bits set.
        #expect(!parses(certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x13]) + tlv(0x04, tlv(0x30, tlv(0x02, [0xFF]))))]))) // Negative path length.
        #expect(!parses(certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x25]) + tlv(0x04, tlv(0x30, [])))]))) // Empty EKU.
        #expect(!parses(certificate(extensions: [tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x13]) + tlv(0x04, tlv(0x30, []) + [0x00]))]))) // Trailing.
        #expect(!parses(certificate(signature: tlv(0x03, [0x01, 0x30, 0x00])))) // Signature with unused bits.
        #expect(!parses(certificate(signature: tlv(0x04, [0x30, 0x00])))) // Not a bit string.

        // Errors are located at the start of what failed, in the whole certificate.
        func failure(_ der: [UInt8]) -> LocatedBytesError? {
            do throws(LocatedBytesError) {
                _ = try X509Certificate(locating: der.span.bytes)
                return nil
            } catch {
                return error
            }
        }
        func offset(of part: [UInt8], in der: [UInt8]) throws -> Int { try #require(der.firstRange(of: part)).lowerBound }
        let duplicate = certificate(extensions: [basic, usage, basic]) // The second `basic`, an extension.
        try #expect(failure(duplicate) == LocatedBytesError(.invalidValue, byteOffset: offset(of: usage + basic, in: duplicate) + usage.count))
        let badUsage = tlv(0x30, tlv(0x06, [0x55, 0x1D, 0x0F]) + tlv(0x04, tlv(0x03, [0x07, 0x81]))) // Padding bits set.
        let withBadUsage = certificate(extensions: [basic, badUsage])
        try #expect(failure(withBadUsage) == LocatedBytesError(.invalidValue, byteOffset: offset(of: badUsage, in: withBadUsage)))
        let oneTime = tlv(0x30, tlv(0x17, Array("260101000000Z".utf8))) // A field of the TBSCertificate.
        let withOneTime = certificate(validity: oneTime)
        try #expect(failure(withOneTime) == LocatedBytesError(.insufficientData, byteOffset: offset(of: oneTime, in: withOneTime)))
        let notBitString = tlv(0x04, [0x30, 0x00]) // The certificate's own element.
        let withOctets = certificate(signature: notBitString)
        try #expect(failure(withOctets) == LocatedBytesError(.mismatch, byteOffset: offset(of: notBitString, in: withOctets)))
        let emptySet = tlv(0x30, tlv(0x31, tlv(0x30, tlv(0x06, [0x55, 0x04, 0x03]) + tlv(0x0C, Array("Test".utf8)))) + tlv(0x31, []))
        let withEmptySet = tlv(0x30, tlv(0x30, tlv(0xA0, tlv(0x02, [0x02])) + tlv(0x02, [0x01]) + algorithm + emptySet + validity + name + key)
            + algorithm + tlv(0x03, [0x00, 0x30, 0x00]))
        try #expect(failure(withEmptySet) == LocatedBytesError(.invalidValue, byteOffset: offset(of: emptySet, in: withEmptySet) + emptySet.count - 2))
        #expect(failure(good) == nil)

        // Common names in BMP (UTF-16BE) and Universal (UTF-32BE) strings; malformed ones read as nil.
        func commonName(_ tag: UInt8, _ value: [UInt8]) throws -> String? {
            let subject = tlv(0x30, tlv(0x31, tlv(0x30, tlv(0x06, [0x55, 0x04, 0x03]) + tlv(tag, value))))
            let der = tlv(0x30, tlv(0x30, tlv(0xA0, tlv(0x02, [0x02])) + tlv(0x02, [0x01]) + algorithm + name + validity + subject + key)
                + algorithm + tlv(0x03, [0x00, 0x30, 0x00]))
            return try X509Certificate(derEncoded: der.span.bytes).subject.commonName
        }
        let text = "Tést 𝄞"
        try #expect(commonName(0x1E, text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }) == text)
        try #expect(commonName(0x1C, text.unicodeScalars.flatMap { scalar in (0..<4).map { UInt8(truncatingIfNeeded: scalar.value >> (24 - 8 * $0)) } }) == text)
        try #expect(commonName(0x1E, [0x00, 0x54, 0x00]) == nil) // Odd length.
        try #expect(commonName(0x1E, [0xD8, 0x34]) == nil) // A lone surrogate.
        try #expect(commonName(0x1C, [0x00, 0x11, 0x00, 0x00]) == nil) // Beyond Unicode.
    }

    @Test func pem() throws {
        let one: [UInt8] = [0x30, 0x03, 0x02, 0x01, 0x07]
        let two = [UInt8](0..<200)
        func block(_ bytes: [UInt8], label: String = "CERTIFICATE") -> String {
            "-----BEGIN \(label)-----\n" + Data(bytes).base64EncodedString(options: .lineLength64Characters) + "\n-----END \(label)-----\n"
        }
        let text = "Subject: one\n" + block(one) + "\nbetween\r\n" + block([9, 9], label: "PRIVATE KEY") + block(two).replacingOccurrences(of: "\n", with: "\r\n") + "trailer"
        #expect(try X509Certificate.decodePEM(text) == [one, two])
        #expect(try X509Certificate.decodePEM("no blocks here") == [])
        #expect(try X509Certificate.decodePEM(block([1])) == [[1]])
        #expect(try X509Certificate.decodePEM(block([1, 2])) == [[1, 2]])
        for bad in ["-----BEGIN CERTIFICATE-----\nAQ=\n-----END CERTIFICATE-----", // Short padding.
                    "-----BEGIN CERTIFICATE-----\nAR==\n-----END CERTIFICATE-----", // Nonzero padding bits.
                    "-----BEGIN CERTIFICATE-----\nAQ==AQ==\n-----END CERTIFICATE-----", // Data after padding.
                    "-----BEGIN CERTIFICATE-----\nAQ*=\n-----END CERTIFICATE-----", // Outside the alphabet.
                    "-----BEGIN CERTIFICATE-----\nAQID\n-----END PRIVATE KEY-----", // Wrong end label.
                    "-----BEGIN CERTIFICATE-----\nAQID\n"] { // No end.
            #expect(throws: BytesError.invalidValue, "\(bad)") { _ = try X509Certificate.decodePEM(bad) }
        }
    }
}

/// A copy of an optional span's bytes.
func bytes(_ span: RawSpan?) -> [UInt8]? {
    guard let span else { return nil }
    return [UInt8](copying: span)
}

/// Reads every field of a certificate that parsed (for the mutation test): none may trap.
func exercise(_ certificate: borrowing X509Certificate) {
    _ = certificate.version
    _ = certificate.tbsCertificate.byteCount + certificate.serialNumber.byteCount + certificate.signature.byteCount
    _ = certificate.signatureAlgorithm.description
    _ = certificate.signatureAlgorithmParameters?.byteCount
    _ = certificate.publicKeyAlgorithm.description
    _ = certificate.publicKeyParameters?.byteCount
    _ = certificate.namedCurve?.description
    _ = certificate.publicKey.byteCount + certificate.subjectPublicKeyInfo.byteCount
    _ = certificate.notBefore.secondsSince1970 + certificate.notAfter.secondsSince1970
    _ = certificate.notBefore.description
    _ = certificate.basicConstraints
    _ = certificate.keyUsage
    _ = certificate.isSelfIssued
    func readAll(_ name: borrowing X509Name) {
        _ = name.commonName
        var attributes = name.attributes
        while let attribute = attributes.next() {
            _ = attribute.string; _ = attribute.type.description
        }
    }
    readAll(certificate.issuer)
    readAll(certificate.subject)
    if var usages = certificate.extendedKeyUsage {
        while let usage = usages.next() {
            _ = usage.description
        }
    }
    var extensions = certificate.extensions
    while let item = extensions.next() {
        _ = item.identifier.description; _ = item.value.byteCount
    }
}

/// Every system root against OpenSSL and Security, field by field.
@Suite(.bulk) struct X509BulkTests {
    @Test(.enabled(if: systemRootsPEM != nil && opensslPath != nil)) func systemRootCertificates() throws {
        let roots = try X509Certificate.decodePEM(#require(systemRootsPEM))
        #expect(roots.count > 100)
        #expect(try X509Tests.crossCheckRoots(roots) > 100)
    }
}
