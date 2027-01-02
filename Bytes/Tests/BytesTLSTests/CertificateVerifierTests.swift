import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Foundation
import Testing

// Certificate chain validation: the chains `Tools/test-data fetch tls-certificates` makes with OpenSSL, one per rule, with
// OpenSSL's verdict on each; chains real servers sent; and hostile ones, which must be refused, never trap or run on.

/// The files of the tls-certificates set.
private enum Fixture {
    static func text(_ name: String, set: String = "tls-certificates") throws -> [UInt8] {
        try [UInt8](Data(contentsOf: TestData.file(set: set, name: name)))
    }

    /// The certificates of a PEM file. (The text is a variable: a span of a temporary, passed to a throwing function, makes
    /// Swift 6.4.4 emit IR that its verifier refuses.)
    static func certificates(_ name: String, set: String = "tls-certificates") throws -> [[UInt8]] {
        let text = try text(name, set: set)
        return try X509Certificate.decodePEM(text.span.bytes)
    }

    static func store(_ name: String) throws -> TrustStore { try TrustStore(pem: text("\(name).store.pem")) }

    static func chain(_ name: String) throws -> [[UInt8]] {
        try Fixture.certificates("\(name).chain.pem")
    }

    /// 2027-01-01, when most chains are looked at.
    static let time = 1_798_761_600
}

/// The verifier's verdict: nil if the chain is good.
private func verdict(_ chain: [[UInt8]], _ store: TrustStore, host: String = "www.example.com", time: Int = Fixture.time) -> CertificateError? {
    let name = Array(host.utf8)
    do {
        try CertificateVerifier(trustStore: store).verify(chain: chain, host: name.span.bytes, unixTime: time)
        return nil
    } catch {
        return error
    }
}

/// One line of `cases.tsv`.
struct CertificateCase: CustomTestStringConvertible {
    var name: String, host: String, time: Int, expected: String, openSSL: String, sentence: String, difference: String
    var testDescription: String { name }

    /// The error `cases.tsv` names; nil for `ok`. (`description` is a sentence, not the case's name.)
    func expectedError() throws -> CertificateError? {
        let names: [String: CertificateError] = [
            "unableToGetLocalIssuer": .unableToGetLocalIssuer, "selfSigned": .selfSigned, "selfSignedInChain": .selfSignedInChain,
            "expired": .expired, "notYetValid": .notYetValid, "hostNameMismatch": .hostNameMismatch,
            "unsupportedCriticalExtension": .unsupportedCriticalExtension, "signatureFailure": .signatureFailure,
            "pathLengthExceeded": .pathLengthExceeded, "chainTooLong": .chainTooLong,
            "notCertificateAuthority": .notCertificateAuthority, "wrongPurpose": .wrongPurpose,
            "nameConstraintViolation": .nameConstraintViolation, "weakKey": .weakKey, "weakHash": .weakHash,
            "unsupportedAlgorithm": .unsupportedAlgorithm,
        ]
        guard expected != "ok" else { return nil }
        let error: CertificateError = try #require(names[expected])
        return error
    }

    static let all: [CertificateCase] = {
        guard let file = try? TestData.file(set: "tls-certificates", name: "cases.tsv"),
              let rows = try? TabSeparated.rows(contentsOf: file, droppingHeader: true) else { return [] }
        return rows.compactMap { row in
            guard row.count == 7, let time = Int(row[2]) else { return nil }
            return CertificateCase(name: row[0], host: row[1], time: time, expected: row[3], openSSL: row[4], sentence: row[5], difference: row[6])
        }
    }()
}

struct CertificateVerifierTests {
    @Test func casesAreThere() throws {
        _ = try TestData.file(set: "tls-certificates", name: "cases.tsv")
        #expect(CertificateCase.all.count > 100)
    }

    @Test(arguments: CertificateCase.all) func verdictIsExpected(_ item: CertificateCase) throws {
        let result = try verdict(Fixture.chain(item.name), Fixture.store(item.name), host: item.host, time: item.time)
        #expect(try result == item.expectedError())
        // The generator checked that OpenSSL agrees, or the difference is explained. Its number and sentence are ours too, but
        // for those OpenSSL has several of: excluded names, addresses, names of other kinds, and issuers' keys.
        if let result, item.difference.isEmpty, !["48", "51", "64", "67", "85"].contains(item.openSSL) {
            #expect(item.openSSL == "\(result.openSSLCode)")
            #expect(result.description == item.sentence)
        }
    }

    /// The times a good chain is good for, to the second, for whoever remembers it: at the first and the last it's good, and a second before and after it isn't (or,
    /// where there's another path, is by that one, whose times are others).
    @Test(arguments: CertificateCase.all.filter { $0.expected == "ok" }) func validity(_ item: CertificateCase) throws {
        let chain = try Fixture.chain(item.name), store = try Fixture.store(item.name), name = Array(item.host.utf8)
        func validity(at time: Int) throws -> ClosedRange<Int> { try CertificateVerifier(trustStore: store).verify(chain: chain, host: name.span.bytes, unixTime: time).validity }
        let times = try validity(at: item.time)
        #expect(times.contains(item.time))
        #expect(try validity(at: times.lowerBound).contains(times.lowerBound) && validity(at: times.upperBound).contains(times.upperBound))
        for (time, problem) in [(times.lowerBound - 1, CertificateError.notYetValid), (times.upperBound + 1, .expired)] {
            do {
                let others = try validity(at: time)
                #expect(others.contains(time) && !others.contains(item.time) || others != times)
            } catch { #expect(error as? CertificateError == problem) }
        }
    }

    @Test func emptyChainAndStore() throws {
        #expect(try verdict([], Fixture.store("valid")) == .malformed)
        #expect(verdict([[]], TrustStore()) == .malformed)
        #expect(try verdict(Fixture.chain("valid"), TrustStore()) == .unableToGetLocalIssuer)
        #expect(try verdict(Fixture.chain("untrusted-root"), TrustStore()) == .selfSignedInChain)
    }

    /// An extension twice, and an outer signature algorithm that isn't the signed one: both malformed, in the server's
    /// certificate and in an issuer's.
    @Test func editedCertificates() throws {
        let store = try Fixture.store("valid"), chain = try Fixture.chain("valid")
        func replacing(_ old: [UInt8], _ new: [UInt8], in bytes: [UInt8], last: Bool = false) throws -> [UInt8] {
            let range = try #require(last ? bytes.ranges(of: old).last : bytes.ranges(of: old).first)
            var result = bytes
            result.replaceSubrange(range, with: new)
            return result
        }
        // subjectKeyIdentifier made a second keyUsage; ecdsaWithSHA256 made ecdsaWithSHA384 outside only.
        for index in 0...1 {
            var twice = chain, algorithm = chain
            twice[index] = try replacing([0x06, 0x03, 0x55, 0x1D, 0x0E], [0x06, 0x03, 0x55, 0x1D, 0x0F], in: chain[index])
            algorithm[index] = try replacing([0xCE, 0x3D, 0x04, 0x03, 0x02], [0xCE, 0x3D, 0x04, 0x03, 0x03], in: chain[index], last: true)
            #expect(verdict(twice, store) == .malformed)
            #expect(verdict(algorithm, store) == .malformed)
        }
    }

    /// RSA keys of more than 4,096 bits verify both paddings, and only what's signed by them; for anything else they aren't there.
    @Test(arguments: [4104, 8192]) func largeRSAKeys(bits: Int) throws {
        let root = try Fixture.certificates("valid-rsa-\(bits).store.pem")[0], other = try Fixture.certificates("valid-rsa-\(12296 - bits).store.pem")[0]
        let issuer = try X509Certificate(derEncoded: root.span.bytes), stranger = try X509Certificate(derEncoded: other.span.bytes)
        guard case let .largeRSA(key) = VerificationKey(certificate: issuer) else { return #expect(Bool(false), "no key") }
        #expect(key.modulusBitCount == bits && key.modulusByteCount == bits / 8)
        #expect(throws: BytesError.invalidValue) { _ = try RSA.PublicKey(derRepresentation: issuer.subjectPublicKeyInfo) }
        for (name, algorithm, otherAlgorithm) in [
            ("valid-rsa-\(bits)", VerificationKey.Algorithm.rsaPKCS1(.sha256), VerificationKey.Algorithm.rsaPKCS1(.sha384)),
            ("valid-rsa-\(bits)-pss", .rsaPSS(RSA.PSSParameters(digestAlgorithm: .sha384)), .rsaPSS(RSA.PSSParameters(digestAlgorithm: .sha384, saltByteCount: 47))),
        ] {
            let leaf = try Fixture.chain(name)[0], certificate = try X509Certificate(derEncoded: leaf.span.bytes)
            #expect(certificate.isSigned(by: issuer) && !certificate.isSigned(by: stranger))
            let signature = [UInt8](copying: certificate.signature), message = [UInt8](copying: certificate.tbsCertificate)
            func isValid(_ signature: [UInt8], _ message: [UInt8], _ algorithm: VerificationKey.Algorithm) -> Bool {
                VerificationKey(certificate: issuer)!.isValidSignature(signature.span.bytes, for: message.span.bytes, algorithm)
            }
            #expect(isValid(signature, message, algorithm))
            #expect(!isValid(signature, message + [0], algorithm) && !isValid(signature, message, otherAlgorithm))
            for wrong: VerificationKey.Algorithm in [.rsaPKCS1(.sha1), .rsaPSS(RSA.PSSParameters(digestAlgorithm: .sha256)), .rsaPSS(RSA.PSSParameters(digestAlgorithm: .sha384, saltByteCount: 900)),
                                                     .rsaPSS(RSA.PSSParameters(digestAlgorithm: .sha384, saltByteCount: .max)), .rsaPSS(RSA.PSSParameters(digestAlgorithm: .sha384, saltByteCount: -1)), .ecdsa(.sha256), .ed25519] {
                #expect(!isValid(signature, message, wrong))
            }
            for offset in [0, 1, signature.count / 2, signature.count - 1] {
                var changed = signature
                changed[offset] ^= 1
                #expect(!isValid(changed, message, algorithm))
            }
            for changed in [Array(signature.dropLast()), signature + [0], [0] + signature, [UInt8](repeating: 0xFF, count: signature.count), [UInt8](repeating: 0, count: signature.count), []] {
                #expect(!isValid(changed, message, algorithm))
            }
        }
    }

    /// Every rule holds for a trusted issuer whatever way the store was given it.
    @Test func storesFromDER() throws {
        let roots = try Fixture.certificates("valid.store.pem")
        let chain = try Fixture.chain("valid")
        #expect(try verdict(chain, TrustStore(der: roots)) == nil)
        var store = try Fixture.store("no-root")
        #expect(verdict(chain, store) == .unableToGetLocalIssuer)
        try store.add(der: roots)
        #expect(store.count == 2)
        #expect(verdict(chain, store) == nil)
        #expect(throws: CertificateError.malformed) { _ = try TrustStore(der: [roots[0], Array(roots[0].dropLast())]) }
        #expect(throws: CertificateError.malformed) { try store.add(der: [[0x30, 0x00]]) }
        #expect(store.count == 2)
    }
}

// MARK: - Names

struct CertificateNameTests {
    /// A subject alternative name extension's value.
    private static func names(_ items: [(tag: UInt8, value: [UInt8])]) -> [UInt8] { list(0x30, items.map { element($0.tag, $0.value) }) }

    private static func element(_ tag: UInt8, _ value: [UInt8]) -> [UInt8] {
        value.count < 0x80 ? [tag, UInt8(value.count)] + value
            : [tag, 0x83, UInt8(value.count >> 16), UInt8(value.count >> 8 & 0xFF), UInt8(value.count & 0xFF)].filter { value.count > 0xFFFF || $0 != 0x83 } + value
    }

    private static func list(_ tag: UInt8, _ items: [[UInt8]]) -> [UInt8] {
        let contents = Array(items.joined())
        guard contents.count > 0x7F else { return [tag, UInt8(contents.count)] + contents }
        var length: [UInt8] = [], rest = contents.count
        while rest > 0 { length.insert(UInt8(rest & 0xFF), at: 0); rest >>= 8 }
        return [tag, 0x80 | UInt8(length.count)] + length + contents
    }

    private func isNamed(_ host: String, _ items: [(tag: UInt8, value: [UInt8])]) throws -> Bool {
        let host = Array(host.utf8), value = Self.names(items)
        return try HostIdentity(host.span.bytes).isNamed(in: value.span.bytes)
    }

    @Test(arguments: [
        ("example.com", "example.com", true), ("EXAMPLE.com", "example.COM", true), ("example.com.", "example.com", true),
        ("example.com", "example.com.", false), ("example.com", "example.org", false), ("example.com", "", false),
        ("example.com", ".example.com", false), ("a.example.com", ".example.com", false), ("a.example.com", "example.com", false),
        ("a.example.com", "*.example.com", true), ("A.example.com", "*.EXAMPLE.com", true), ("a.b.example.com", "*.example.com", false),
        ("example.com", "*.example.com", false), ("a.example.com", "*a.example.com", false), ("a.example.com", "*", false),
        ("example.com", "*.com", false), ("localhost", "*", false), ("localhost", "localhost", true), ("a.example.com", "*..com", false),
        ("a.example.com", "a.*.com", false), ("a.b.example.com", "*.*.example.com", false), ("a.example.com", "**.example.com", false),
        ("xn--bcher-kva.example", "xn--bcher-kva.example", true), ("a_b.example.com", "a_b.example.com", true),
        ("a.example.com", "a.example.com\0", false), ("a.example.com", "a.example.com\0.example.org", false),
        ("a.example.com", "a.example.com ", false), ("a.example.com", "*.example.com\0", false), ("a.example.com", "*.exämple.com", false),
    ]) func dnsNames(host: String, name: String, expected: Bool) throws {
        #expect(try isNamed(host, [(0x82, Array(name.utf8))]) == expected)
        // The same bytes as another kind of name are never a host's.
        #expect(try !isNamed(host, [(0x81, Array(name.utf8)), (0x86, Array(name.utf8))]))
    }

    @Test(arguments: [
        ("192.0.2.1", [192, 0, 2, 1]), ("0.0.0.0", [0, 0, 0, 0]), ("255.255.255.255", [255, 255, 255, 255]),
        ("::", Array(repeating: 0, count: 16)), ("::1", Array(repeating: 0, count: 15) + [1]), ("[::1]", Array(repeating: 0, count: 15) + [1]),
        ("2001:db8::1", [0x20, 0x01, 0x0D, 0xB8] + Array(repeating: 0, count: 11) + [1]),
        ("1:2:3:4:5:6:7:8", [0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8]),
        ("1::", [0, 1] + Array(repeating: 0, count: 14)), ("1:2:3:4:5:6:7::", [0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 0]),
        ("::ffff:192.0.2.1", Array(repeating: 0, count: 10) + [255, 255, 192, 0, 2, 1]),
        ("1:2:3:4:5:6:1.2.3.4", [0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 1, 2, 3, 4]),
    ] as [(String, [UInt8])]) func addresses(host: String, address: [UInt8]) throws {
        #expect(try isNamed(host, [(0x82, Array("example.com".utf8)), (0x87, address)]))
        #expect(try !isNamed(host, [(0x82, Array(host.utf8))]))
        var other = address
        other[other.count - 1] ^= 1
        #expect(try !isNamed(host, [(0x87, other)]))
        #expect(try !isNamed(host, [(0x87, address.count == 4 ? Array(repeating: 0, count: 10) + [255, 255] + address : Array(address.suffix(4)))]))
    }

    @Test(arguments: [
        "", ".", "..", ".example.com", "example..com", "example.com..", "*.example.com", "exam ple.com", "example.com\0", "exämple.com",
        "1.2.3", "1.2.3.4.5", "1.2.3.256", "01.2.3.4", "1.2.3.4.", "2130706433", "example.123", "[1.2.3.4]", "[example.com]", "[::1",
        "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1::2::3", ":::", ":1::", "1:2:3:4:5:6:7:8::", "::12345", "::1%en0", "1:", "::1:", "::1.2.3",
        "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3.4:5", "::g", String(repeating: "a", count: 64) + ".com", String(repeating: "a.", count: 127) + "com",
    ]) func hostsRefused(_ host: String) {
        let bytes = Array(host.utf8)
        #expect(throws: CertificateError.hostNameMismatch) { _ = try HostIdentity(bytes.span.bytes).address == nil }
    }

    /// The name a certificate is good for a host by, as it is written there.
    @Test func shownNames() throws {
        let root = TestAuthority(root: TestDER.name(common: "Root"))
        let names: [(UInt8, [UInt8])] = [(0x81, Array("a.example.com".utf8)), (0x82, Array("*.Example.com".utf8)), (0x82, Array("a.example.com".utf8)), (0x82, Array("b.test".utf8)), (0x87, [192, 0, 2, 1])]
        let certificate = root.server(TestDER.name(common: "c.test"), [TestDER.alternativeNames(names)]), parsed = try X509Certificate(derEncoded: certificate.span.bytes)
        for (host, name) in [("a.example.com", "*.Example.com"), ("B.test", "b.test"), ("192.0.2.1", "192.0.2.1"), ("192.0.2.2", nil), ("c.test", nil), ("", nil)] as [(String, String?)] {
            #expect(parsed.alternativeName(for: Array(host.utf8).span.bytes) == name, "\(host)")
        }
        let bare = root.server(TestDER.name(common: "c.test"), [TestDER.isAuthority]), other = try X509Certificate(derEncoded: bare.span.bytes)
        #expect(other.alternativeName(for: Array("c.test".utf8).span.bytes) == nil)
    }

    @Test func malformedNames() {
        let good = Self.element(0x82, Array("example.com".utf8))
        for value in [
            [], [0x30, 0x00], [0x30], [0x31, 0x02, 0x82, 0x00], Self.list(0x30, [good]) + [0], Self.list(0x30, [good, [0x82, 0x05, 0x61]]),
            Self.list(0x30, [good, [0x04, 0x00]]), Self.list(0x30, [good, [0x89, 0x00]]), Self.list(0x30, [good, [0x87, 0x05, 1, 2, 3, 4, 5]]),
            Self.list(0x30, [good, [0x87, 0x00]]), Self.list(0x30, [good, [0xA2, 0x00]]),
        ] as [[UInt8]] {
            let host = Array("example.com".utf8)
            #expect(throws: CertificateError.malformed) { _ = try HostIdentity(host.span.bytes).isNamed(in: value.span.bytes) }
        }
    }

    /// Checks a name against constraints: nil if it's allowed.
    private func constraint(
        permitted: [(tag: UInt8, value: [UInt8])] = [], excluded: [(tag: UInt8, value: [UInt8])] = [],
        _ name: (tag: UInt8, value: [UInt8]), comparisons: Int = 100
    ) -> CertificateError? {
        var lists: [[UInt8]] = []
        for (tag, items) in [(0xA0, permitted), (0xA1, excluded)] as [(UInt8, [(tag: UInt8, value: [UInt8])])] where !items.isEmpty {
            lists.append(Self.list(tag, items.map { Self.list(0x30, [Self.element($0.tag, $0.value)]) }))
        }
        let value = Self.list(0x30, lists), names = Self.names([name])
        var comparisons = comparisons
        do {
            try NameConstraints(value.span.bytes).check(names: names.span.bytes, comparisons: &comparisons)
            return nil
        } catch {
            return error
        }
    }

    @Test(arguments: [
        // name, constraint, permitted, excluded
        ("a.example.com", "example.com", true, true), ("example.com", "example.com", true, true), ("EXAMPLE.com", "example.COM", true, true),
        ("a.b.example.com", "example.com", true, true), ("badexample.com", "example.com", false, false), ("com", "example.com", false, false),
        ("example.com", "", true, true), ("a.example.com", ".example.com", true, true), ("example.com", ".example.com", false, true),
        ("*.example.com", "example.com", true, true), ("*.example.com", "a.example.com", false, true), ("*.example.com", "a.b.example.com", false, false),
        ("*.example.com", ".a.example.com", false, true), ("*.example.com", "example.org", false, false), ("*.com", "example.com", false, true),
        ("a.example.com\0", "example.com", false, true), ("a.example.com.", "example.com", false, true), ("", "example.com", false, true),
        ("a.example.org\0.example.com", "example.com", false, true),
    ]) func dnsConstraints(name: String, base: String, isPermitted: Bool, isExcluded: Bool) {
        let name = (tag: UInt8(0x82), value: Array(name.utf8)), base = (tag: UInt8(0x82), value: Array(base.utf8))
        #expect(constraint(permitted: [base], name) == (isPermitted ? nil : .nameConstraintViolation))
        #expect(constraint(excluded: [base], name) == (isExcluded ? .nameConstraintViolation : nil))
        // Permitted and excluded: excluded.
        #expect(constraint(permitted: [base], excluded: [base], name) == .nameConstraintViolation || (!isExcluded && !isPermitted))
        // One of several permitted is enough.
        #expect(constraint(permitted: [(0x82, Array("example.net".utf8)), base], name) == (isPermitted ? nil : .nameConstraintViolation))
    }

    @Test func addressConstraints() {
        let v4: [UInt8] = [192, 0, 2, 0, 255, 255, 255, 0]
        let v6: [UInt8] = [0x20, 0x01, 0x0D, 0xB8] + Array(repeating: 0, count: 12) + [255, 255, 255, 255] + Array(repeating: 0, count: 12)
        let inside: [UInt8] = [192, 0, 2, 9], outside: [UInt8] = [192, 0, 3, 9]
        let inside6: [UInt8] = [0x20, 0x01, 0x0D, 0xB8] + Array(repeating: 7, count: 12)
        #expect(constraint(permitted: [(0x87, v4)], (0x87, inside)) == nil)
        #expect(constraint(permitted: [(0x87, v4)], (0x87, outside)) == .nameConstraintViolation)
        #expect(constraint(permitted: [(0x87, v4)], (0x87, inside6)) == .nameConstraintViolation)
        #expect(constraint(permitted: [(0x87, v4), (0x87, v6)], (0x87, inside6)) == nil)
        #expect(constraint(excluded: [(0x87, v4)], (0x87, inside)) == .nameConstraintViolation)
        #expect(constraint(excluded: [(0x87, v4)], (0x87, inside6)) == nil)
        // Constraints on one type of name say nothing of another (RFC 5280, 4.2.1.10).
        #expect(constraint(permitted: [(0x87, v4)], (0x82, Array("example.com".utf8))) == nil)
        for range in [[], [192, 0, 2, 1], [192, 0, 2, 0, 255, 0, 255, 0], [192, 0, 2, 0, 255, 255, 253, 0], [192, 0, 2, 0, 0, 0, 0, 1]] as [[UInt8]] {
            #expect(constraint(permitted: [(0x87, range)], (0x87, inside)) == .malformed)
        }
    }

    @Test func otherConstraints() {
        let name = (tag: UInt8(0x82), value: Array("example.com".utf8))
        // One of another kind says nothing of it, whether it can be compared or not.
        for tag in [0x81, 0x86, 0xA0, 0xA3, 0xA5, 0x88] as [UInt8] {
            #expect(constraint(permitted: [(tag, Array("example.com".utf8))], name) == nil)
            #expect(constraint(excluded: [(tag, Array("example.com".utf8))], name) == nil)
        }
        #expect(constraint(permitted: [(0x82, Array("*.com".utf8))], name) == .malformed)
        #expect(constraint(permitted: [(0x82, Array("a..com".utf8))], name) == .malformed)
        #expect(constraint(permitted: [(0x89, [])], name) == .malformed)
        #expect(constraint(name) == .malformed) // An empty sequence.
        // Past the last comparison, refused.
        let other = (tag: UInt8(0x82), value: Array("example.org".utf8))
        #expect(constraint(excluded: [other, other, other], name, comparisons: 4) == nil)
        #expect(constraint(excluded: [other, other, other], name, comparisons: 3) == .nameConstraintViolation)
        // Constraints on other names are counted too: this many of each would take minutes otherwise.
        let addresses = Array(repeating: (tag: UInt8(0x81), value: [UInt8]()), count: 50000)
        let names = Self.names(Array(repeating: name, count: 50000))
        let constraints = Self.list(0x30, [Self.list(0xA0, addresses.map { Self.list(0x30, [Self.element($0.tag, $0.value)]) })])
        #expect(throws: CertificateError.nameConstraintViolation) {
            var comparisons = 250_000
            try NameConstraints(constraints.span.bytes).check(names: names.span.bytes, comparisons: &comparisons)
        }
        // A minimum of 0, its default, written out; and what RFC 5280 doesn't allow: another one, and a maximum.
        for (range, isTaken) in [([0x80, 1, 0], true), ([0x80, 1, 1], false), ([0x80, 2, 0, 0], false), ([0x80, 0], false), ([0x81, 1, 0], false), ([0x80, 1, 0, 0x81, 1, 1], false)] as [([UInt8], Bool)] {
            let value: [UInt8] = Self.list(0x30, [Self.list(0xA0, [Self.list(0x30, [Self.element(0x82, []), range])])])
            let names = Self.names([name])
            var comparisons = 10, error: CertificateError?
            do { try NameConstraints(value.span.bytes).check(names: names.span.bytes, comparisons: &comparisons) } catch let failure { error = failure }
            #expect(error == (isTaken ? nil : .malformed), "\(range)")
        }
    }
}

// MARK: - Trust stores

struct TrustStoreTests {
    /// Every certificate in the store is found, and with its last byte changed isn't.
    private func expectHolds(_ store: TrustStore, _ certificates: [[UInt8]]) throws {
        #expect(store.count == certificates.count)
        for var der in certificates {
            #expect(try store.contains(X509Certificate(derEncoded: der.span.bytes)))
            der[der.count - 1] ^= 1
            #expect(try !store.contains(X509Certificate(derEncoded: der.span.bytes)))
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: "/etc/ssl/cert.pem"), "no /etc/ssl/cert.pem")) func systemBundle() throws {
        let text = try [UInt8](Data(contentsOf: URL(filePath: "/etc/ssl/cert.pem")))
        try expectHolds(TrustStore(pem: text), X509Certificate.decodePEM(text.span.bytes))
        try expectHolds(TrustStore(pem: text.span.bytes), X509Certificate.decodePEM(text.span.bytes))
    }

    /// The same certificates with other line lengths and ends, and other blocks and text between them.
    @Test(arguments: ["\n", "\r\n"], [64, 76, 48, 1_000_000]) func textForms(lineEnd: String, width: Int) throws {
        let certificates = try ["valid-long", "valid-rsa-sha256", "valid-with-root"].flatMap { try Fixture.chain($0) }
        var text = "Some text with ----- and -----BEGIN" + lineEnd
        for certificate in certificates {
            text += "-----BEGIN EC PARAMETERS-----" + lineEnd + "BggqhkjOPQMBBw==" + lineEnd + "-----END EC PARAMETERS-----" + lineEnd
            text += "-----BEGIN CERTIFICATE-----" + lineEnd
            let characters = Array(Data(certificate).base64EncodedString())
            for start in stride(from: 0, to: characters.count, by: width) {
                text += String(characters[start..<min(start + width, characters.count)]) + lineEnd
            }
            text += "-----END CERTIFICATE-----" + lineEnd
        }
        try expectHolds(TrustStore(pem: Array(text.utf8)), certificates)
        // Without the last line's end.
        try expectHolds(TrustStore(pem: Array(text.utf8.dropLast(lineEnd.utf8.count))), certificates)
    }

    @Test func malformedBundles() throws {
        let good = try Fixture.text("valid-long.chain.pem")
        for text in ["", "no certificates", "-----BEGIN CERTIFICATE-----", "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n",
                     "-----BEGIN CERTIFICATE-----\nMIIB\n-----END X509 CRL-----\n", "-----BEGIN CERTIFICATE-----\nM!IB\n-----END CERTIFICATE-----\n"] {
            #expect(throws: CertificateError.malformed) { _ = try TrustStore(pem: Array(text.utf8)) }
            #expect(throws: CertificateError.malformed) { _ = try TrustStore(pem: good + (text.isEmpty || text.hasPrefix("no") ? "-----BEGIN CERTIFICATE-----\n" : text).utf8) }
        }
        // An end line first.
        #expect(throws: CertificateError.malformed) { _ = try TrustStore(pem: "-----END CERTIFICATE-----\n-----BEGIN CERTIFICATE-----\n".utf8 + []) }
        #expect(try TrustStore(pem: "-----END CERTIFICATE-----\n".utf8 + good).count == 4)
        // Cut short anywhere, a bundle is refused or has only whole certificates.
        let certificates = try X509Certificate.decodePEM(good.span.bytes)
        for count in stride(from: 0, to: good.count, by: 13) {
            guard let store = try? TrustStore(pem: Array(good[..<count])) else { continue }
            try expectHolds(store, Array(certificates.prefix(store.count)))
        }
    }

    /// Base64 damaged past a certificate's subject: it isn't trusted, and the others are.
    @Test func damagedCertificate() throws {
        var text = try Fixture.text("valid-rsa-sha256.store.pem") // Longer than what indexing decodes.
        let chain = try Fixture.chain("valid-rsa-sha256")
        #expect(try verdict(chain, TrustStore(pem: text)) == nil)
        text[text.count - 60] = UInt8(ascii: "!")
        #expect(try verdict(chain, TrustStore(pem: text)) == .unableToGetLocalIssuer)
        #expect(try verdict(chain, TrustStore(pem: text + Fixture.text("valid-rsa-sha256.store.pem"))) == nil)
    }
}

// MARK: - Real chains

/// Each host whose chain was kept, and OpenSSL's verdict on it then: `ok`, or its error's number.
private let realChains: [(host: String, openSSL: String, time: Int)] = {
    guard let file = try? TestData.file(set: "tls-chains", name: "chains.tsv"),
          let rows = try? TabSeparated.rows(contentsOf: file, droppingHeader: true) else { return [] }
    return rows.compactMap { row in row.count == 3 ? Int(row[1]).map { (row[0], row[2], $0) } : nil }
}()

@Suite(.enabled(if: !realChains.isEmpty, "TestData/tls-chains isn't there: Tools/test-data fetch tls-chains"))
struct RealChainTests {
    @Test(arguments: realChains) func realChain(host: String, openSSL: String, time: Int) throws {
        let store = try TrustStore(pem: Fixture.text("roots.pem", set: "tls-chains"))
        let chain = try Fixture.certificates("\(host).pem", set: "tls-chains")
        let result = verdict(chain, store, host: host, time: time)
        #expect(result.map { "\($0.openSSLCode)" } ?? "ok" == openSSL)
        guard result == nil else { return }
        #expect(verdict(chain, store, host: "www.example.net", time: time) == .hostNameMismatch)
        #expect(verdict(chain, store, host: host, time: time + 366 * 86400) == .expired)
        #expect(verdict(chain, store, host: host, time: time - 20 * 366 * 86400) == .notYetValid)
        #expect(verdict([chain[0]], store, host: host, time: time) == .unableToGetLocalIssuer)
        #expect(verdict(chain, TrustStore(), host: host, time: time) != nil)
        // The server's certificate last instead of first: another one is taken as the server's.
        #expect(verdict(chain.reversed(), store, host: host, time: time) != nil)
    }
}

// MARK: - Hostile chains

/// Changing a byte of a certificate the server sends must always refuse the chain: every byte is signed, or is the
/// signature, or is its algorithm, which the signed part repeats.
private func expectRefused(_ name: String, certificate index: Int, offsets: some Sequence<Int>, masks: [UInt8]) throws {
    let store = try Fixture.store(name), chain = try Fixture.chain(name)
    let host = CertificateCase.all.first { $0.name == name }?.host ?? ""
    #expect(verdict(chain, store, host: host) == nil)
    for offset in offsets where offset < chain[index].count {
        for mask in masks {
            var changed = chain
            changed[index][offset] ^= mask
            #expect(verdict(changed, store, host: host) != nil, "\(name): certificate \(index), byte \(offset) ^ \(mask)")
        }
    }
}

struct HostileChainTests {
    @Test(arguments: [("valid", 0), ("valid", 1), ("valid-rsa-sha256", 0), ("valid-name-permitted", 1)])
    func truncated(name: String, index: Int) throws {
        let store = try Fixture.store(name), chain = try Fixture.chain(name)
        for count in 0..<chain[index].count {
            var cut = chain
            cut[index] = Array(cut[index][..<count])
            #expect(verdict(cut, store) != nil)
        }
        var longer = chain
        longer[index].append(0)
        #expect(verdict(longer, store) != nil)
    }

    @Test(arguments: [("valid", 0), ("valid", 1), ("valid-name-permitted", 1), ("name-constraint-directory", 1), ("host-ipv6", 0)])
    func changed(name: String, index: Int) throws {
        try expectRefused(name, certificate: index, offsets: stride(from: index, to: 4096, by: 11), masks: [0x01])
    }

    /// A trusted certificate changed: refused or not, never a trap.
    @Test func changedRoot() throws {
        let roots = try Fixture.certificates("valid.store.pem"), chain = try Fixture.chain("valid")
        for offset in roots[0].indices {
            var root = roots[0]
            root[offset] ^= 0x01
            guard let store = try? TrustStore(der: [root]) else { continue }
            let result = verdict(chain, store)
            // The last bytes are the root's own signature, which says nothing.
            if offset > root.count - 60 { #expect(result == nil) }
        }
    }

    /// Issuers of the right name and the wrong key, as many as fit: the limit on signatures ends the search.
    @Test(.timeLimit(.minutes(1))) func manyIssuers() throws {
        let store = try Fixture.store("valid-same-name"), chain = try Fixture.chain("valid-same-name")
        let wrong = Array(repeating: chain[1], count: 200)
        #expect(verdict([chain[0]] + wrong, store) == .signatureFailure)
        #expect(verdict([chain[0]] + wrong.prefix(15) + [chain[2]], store) == .chainTooLong) // The 17th signature, the root's.
        #expect(verdict([chain[0]] + wrong.prefix(14) + [chain[2]], store) == nil)
        // Certificates that issued one another, each of them many times.
        let loop = try Fixture.chain("loop"), other = try Fixture.store("loop")
        #expect(verdict([loop[0]] + Array(repeating: Array(loop.dropFirst()), count: 15).joined(), other) != nil)
    }
}

@Suite(.bulk) struct HostileChainBulkTests {
    @Test(arguments: [
        ("valid", 0), ("valid", 1), ("valid-rsa-sha256", 0), ("valid-pss-sha256", 0), ("valid-name-permitted", 0),
        ("valid-name-permitted", 1), ("host-ipv6", 0), ("valid-p384-sha384", 0),
    ]) func changed(name: String, index: Int) throws {
        try expectRefused(name, certificate: index, offsets: 0..<4096, masks: [0x01, 0x02, 0x10, 0x80, 0xFF])
    }
}

@Suite(.bulk) struct EveryChainBulkTests {
    /// Every case with each byte sent changed, and each certificate cut at each length: a chain that was refused still is
    /// (what's wrong with it is signed), and one that was good is only if the change was to an issuer, which its path may not
    /// need.
    @Test(arguments: CertificateCase.all) func changedAndCut(_ item: CertificateCase) throws {
        let store = try Fixture.store(item.name), chain = try Fixture.chain(item.name)
        for index in chain.indices {
            for offset in chain[index].indices {
                var changed = chain, cut = chain
                changed[index][offset] ^= 0x04
                cut[index] = Array(cut[index][..<offset])
                for sent in [changed, cut] {
                    let result = verdict(sent, store, host: item.host, time: item.time)
                    if item.expected != "ok" || index == 0 { #expect(result != nil, "certificate \(index), byte \(offset)") }
                }
            }
        }
    }
}
