import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import BytesTLSTestSupport
import Testing

// Name constraints on other kinds of names than hosts', over whole chains, and what the verifier passes over and what it doesn't: with the verdicts of OpenSSL
// 3.6 (`openssl verify`) where there's no word about a difference.

/// 2027-01-01.
private let time = 1_798_761_600
private let root = TestAuthority(root: TestDER.name(common: "Root"))
private let localhost = (tag: UInt8(0x82), value: Array("localhost".utf8))

/// The verdict on root → an authority with `extensions` → what `issue` makes, the chain sent without the root.
private func verdict(_ extensions: [[UInt8]], name: [UInt8] = TestDER.name(organization: "CA"), _ issue: (TestAuthority) -> [[UInt8]]) throws -> CertificateError? {
    let authority = root.authority(name, extensions), host = Array("localhost".utf8)
    let verifier = try CertificateVerifier(trustStore: TrustStore(der: [root.certificate]))
    do throws(CertificateError) {
        try verifier.verify(chain: issue(authority) + [authority.certificate], host: host.span.bytes, unixTime: time)
        return nil
    } catch {
        return error
    }
}

/// The same with a server's certificate below the authority: its subject, and its names after `localhost`.
private func verdict(
    permitted: [(tag: UInt8, value: [UInt8])] = [], excluded: [(tag: UInt8, value: [UInt8])] = [], isCritical: Bool = true,
    subject: [UInt8] = TestDER.name(), _ names: [(tag: UInt8, value: [UInt8])] = []
) throws -> CertificateError? {
    try verdict([TestDER.constraints(permitted: permitted, excluded: excluded, isCritical: isCritical)]) {
        [$0.server(subject, [TestDER.alternativeNames([localhost] + names)])]
    }
}

private let violation = CertificateError.nameConstraintViolation

@Suite struct NameConstraintTests {
    private static let organization = "2.5.4.10", common = "2.5.4.3", country = "2.5.4.6", email = "1.2.840.113549.1.9.1"

    private static func directory(_ name: [UInt8]) -> (tag: UInt8, value: [UInt8]) { (0xA4, name) }
    private static func mail(_ address: String) -> (tag: UInt8, value: [UInt8]) { (0x81, Array(address.utf8)) }
    private static func uri(_ text: String) -> (tag: UInt8, value: [UInt8]) { (0x86, Array(text.utf8)) }
    private static func attribute(_ type: String, _ value: String) -> [UInt8] { TestDER.attribute(type, Array(value.utf8)) }

    // MARK: directoryName

    /// A subject that's inside the subtree, outside it, or neither, for there's none; permitted and excluded; critical or not.
    @Test(arguments: [
        // The organization and the common name of the subject; the constraint's; whether it's inside.
        (("Test Org", "x"), ("Test Org", nil), true), (("Other", "x"), ("Test Org", nil), false), ((nil, "x"), ("Test Org", nil), false),
        (("TEST  org ", "x"), (" test Org", nil), true), (("TestOrg", "x"), ("Test Org", nil), false), (("Test Org", "x"), ("Test", nil), false),
        (("Test Org", "x"), ("Test Org", "x"), true), (("Test Org", nil), ("Test Org", "x"), false), (("Test Org", "y"), ("Test Org", "x"), false),
        (("Test Org", "x"), (nil, "x"), false), (("Büro", "x"), ("Büro", nil), true), (("BÜRO", "x"), ("büro", nil), false), (("Test Org", "x"), (nil, nil), true),
    ] as [((String?, String?), (String?, String?), Bool)]) func directories(subject: (String?, String?), base: (String?, String?), isInside: Bool) throws {
        let name = TestDER.name(organization: subject.0, common: subject.1), base = Self.directory(TestDER.name(organization: base.0, common: base.1))
        for isCritical in [true, false] {
            #expect(try verdict(permitted: [base], isCritical: isCritical, subject: name) == (isInside ? nil : violation))
            #expect(try verdict(excluded: [base], isCritical: isCritical, subject: name) == (isInside ? violation : nil))
            // As an alternative name, with an empty subject, and with one that's good: each is to be inside.
            #expect(try verdict(permitted: [base], isCritical: isCritical, [Self.directory(name)]) == (isInside ? nil : violation))
            #expect(try verdict(excluded: [base], isCritical: isCritical, [Self.directory(name)]) == (isInside ? violation : nil))
        }
        let good = TestDER.name(organization: "Good"), permitted = [base, Self.directory(good)]
        #expect(try verdict(permitted: permitted, subject: good, [Self.directory(name)]) == (isInside ? nil : violation))
        #expect(try verdict(permitted: [base], excluded: [base], subject: name) == violation)
    }

    /// An empty subject is no name; no subtree but the whole tree has an empty alternative one.
    @Test func emptyNames() throws {
        let base = Self.directory(TestDER.name(organization: "Test Org")), all = Self.directory(TestDER.name())
        #expect(try verdict(permitted: [base]) == nil)
        #expect(try verdict(excluded: [all]) == nil)
        #expect(try verdict(permitted: [base], [Self.directory(TestDER.name())]) == violation)
        #expect(try verdict(permitted: [all], [Self.directory(TestDER.name())]) == nil)
        #expect(try verdict(excluded: [all], [Self.directory(TestDER.name())]) == violation)
    }

    /// One organization in every string type there is: excluded in whichever it's written. In one that can't be read as text it may be anything, so it's excluded
    /// too, and never permitted. (OpenSSL compares such a one's bytes, and lets it through.)
    @Test func stringTypes() throws {
        let text = "Test Org", ascii = Array(text.utf8), wide = ascii.flatMap { [0, $0] as [UInt8] }, wider = ascii.flatMap { [0, 0, 0, $0] as [UInt8] }
        let readable: [(tag: UInt8, value: [UInt8])] = [(0x0C, ascii), (0x13, ascii), (0x16, ascii), (0x14, ascii), (0x1A, ascii), (0x1E, wide), (0x1C, wider)]
        let unreadable: [(tag: UInt8, value: [UInt8])] = [
            (0x04, ascii), (0x03, [0] + ascii), (0x1E, wide + [0]), (0x1C, wider + [0]), (0x1E, [0xD8, 0]), (0x0C, [0xC3]), (0x13, [0xC3]), (0x16, [0xFF]), (0x19, ascii),
            (0x30, TestDER.element(0x0C, ascii)),
        ]
        func name(_ value: (tag: UInt8, value: [UInt8])) -> [UInt8] { TestDER.relativeNames([TestDER.attribute(Self.organization, value.value, tag: value.tag)], [Self.attribute(Self.common, "x")]) }
        func base(_ value: (tag: UInt8, value: [UInt8])) -> (tag: UInt8, value: [UInt8]) { Self.directory(TestDER.relativeNames([TestDER.attribute(Self.organization, value.value, tag: value.tag)])) }
        for own in readable {
            for other in readable {
                #expect(try verdict(excluded: [base(other)], subject: name(own)) == violation, "\(own.tag) in \(other.tag)")
                #expect(try verdict(permitted: [base(other)], subject: name(own)) == nil)
            }
            for other in unreadable {
                #expect(try verdict(excluded: [base(other)], subject: name(own)) == violation, "\(own.tag) in \(other.tag)")
                #expect(try verdict(excluded: [base(own)], subject: name(other)) == violation, "\(other.tag) in \(own.tag)")
                #expect(try verdict(permitted: [base(other)], subject: name(own)) == violation)
                #expect(try verdict(permitted: [base(own)], subject: name(other)) == violation)
            }
        }
        // The same bytes are the same name, whatever they are; and what else there is to compare still counts.
        for own in unreadable { #expect(try verdict(permitted: [base(own)], subject: name(own)) == nil) }
        let other = Self.directory(TestDER.relativeNames([TestDER.attribute(Self.common, ascii)]))
        #expect(try verdict(excluded: [other], subject: name(unreadable[0])) == nil)
    }

    /// Several attributes in one relative name are a set; several relative names are in an order.
    @Test func relativeNames() throws {
        let (a, b, c) = (Self.attribute(Self.country, "US"), Self.attribute(Self.organization, "Test Org"), Self.attribute(Self.common, "x"))
        let other = TestDER.attribute(Self.organization, Array("TEST ORG".utf8), tag: 0x13)
        for (subject, base, isInside) in [
            (TestDER.relativeNames([a, b], [c]), TestDER.relativeNames([b, a]), true), (TestDER.relativeNames([a, other], [c]), TestDER.relativeNames([b, a]), true), (TestDER.relativeNames([a, b]), TestDER.relativeNames([a]), false),
            (TestDER.relativeNames([a]), TestDER.relativeNames([a, b]), false), (TestDER.relativeNames([a], [b]), TestDER.relativeNames([a, b]), false), (TestDER.relativeNames([a], [b]), TestDER.relativeNames([b], [a]), false),
            (TestDER.relativeNames([a], [b], [c]), TestDER.relativeNames([a], [b]), true), (TestDER.relativeNames([a], [b], [c]), TestDER.relativeNames([b], [c]), false),
        ] as [([UInt8], [UInt8], Bool)] {
            #expect(try verdict(permitted: [Self.directory(base)], subject: subject) == (isInside ? nil : violation))
            #expect(try verdict(excluded: [Self.directory(base)], subject: subject) == (isInside ? violation : nil))
        }
    }

    /// An authority that issues itself another certificate under its own name needn't be inside what its issuer permits; one of another name must be, and so must the
    /// server's certificate, though it has the authority's name.
    @Test func selfIssued() throws {
        let inside = TestDER.name(organization: "Inside", common: "server"), outside = TestDER.name(organization: "CA")
        let constraints = [TestDER.constraints(permitted: [Self.directory(TestDER.name(organization: "Inside"))])]
        let names = [TestDER.alternativeNames([localhost])]
        func chain(_ name: [UInt8], _ subject: [UInt8]) throws -> CertificateError? {
            try verdict(constraints, name: outside) { issuer in
                let next = issuer.authority(name)
                return [next.server(subject, names), next.certificate]
            }
        }
        #expect(try chain(outside, inside) == nil)
        #expect(try chain(TestDER.name(organization: "Differing"), inside) == violation)
        #expect(try chain(TestDER.name(organization: "Inside", common: "CA"), inside) == nil)
        #expect(try chain(outside, outside) == violation)
        #expect(try verdict(constraints, name: outside) { [$0.server(outside, names)] } == violation)
    }

    // MARK: rfc822Name

    @Test(arguments: [
        ("a@example.com", "example.com", true), ("a@sub.example.com", "example.com", false), ("a@sub.example.com", ".example.com", true),
        ("a@example.com", ".example.com", false), ("a@EXAMPLE.com", "example.COM", true), ("a@example.com", "a@example.com", true), ("A@example.com", "a@example.com", false),
        ("a@EXAMPLE.com", "a@example.com", true), ("b@example.com", "a@example.com", false), ("a@badexample.com", "example.com", false), ("\"x@y\"@example.com", "example.com", true),
        ("a@example.com@example.org", "example.com", false),
    ]) func addresses(name: String, base: String, isInside: Bool) throws {
        for isCritical in [true, false] {
            #expect(try verdict(permitted: [Self.mail(base)], isCritical: isCritical, [Self.mail(name)]) == (isInside ? nil : violation))
            #expect(try verdict(excluded: [Self.mail(base)], isCritical: isCritical, [Self.mail(name)]) == (isInside ? violation : nil))
        }
        // In the subject, as they once were, in any string type.
        for tag in [0x16, 0x0C, 0x13] as [UInt8] {
            let subject = TestDER.relativeNames([Self.attribute(Self.common, "x")], [TestDER.attribute(Self.email, Array(name.utf8), tag: tag)])
            #expect(try verdict(permitted: [Self.mail(base)], subject: subject) == (isInside ? nil : violation))
            #expect(try verdict(excluded: [Self.mail(base)], subject: subject) == (isInside ? violation : nil))
        }
        // No other name is one.
        #expect(try verdict(permitted: [Self.mail(base)], subject: TestDER.name(organization: name), [Self.uri("x://\(name)/")]) == nil)
    }

    /// Addresses, and constraints on them, that can't be read: excluded, and not permitted.
    @Test func unreadableAddresses() throws {
        for name in ["", "example.com", "@example.com", "a@", "a@[192.0.2.1]", "a@192.0.2.1", "a\0@example.com", "a@example.com\0", "a@.example.com", "a@exämple.com"] {
            #expect(try verdict(permitted: [Self.mail("example.com")], [Self.mail(name)]) == violation, "\(name)")
            #expect(try verdict(excluded: [Self.mail("example.org")], [Self.mail(name)]) == violation, "\(name)")
        }
        for base in ["", ".", "@example.com", "a@", "example..com", "*.example.com@", "a\0b@example.com"] {
            #expect(try verdict(permitted: [Self.mail(base)], [Self.mail("a@example.com")]) == violation, "\(base)")
            #expect(try verdict(excluded: [Self.mail(base)], [Self.mail("a@example.com")]) == violation, "\(base)")
            #expect(try verdict(permitted: [Self.mail(base)]) == nil)
        }
        let unreadable = TestDER.relativeNames([TestDER.attribute(Self.email, [0xFF], tag: 0x16)])
        #expect(try verdict(excluded: [Self.mail("example.org")], subject: unreadable) == violation)
        #expect(try verdict(excluded: [Self.uri("example.org")], subject: unreadable) == nil)
    }

    // MARK: URI

    @Test(arguments: [
        ("https://example.com/", "example.com", true), ("https://example.com", "example.com", true), ("https://sub.example.com/", "example.com", false),
        ("https://sub.example.com/", ".example.com", true), ("https://example.com/", ".example.com", false), ("https://EXAMPLE.com:8443/x", "example.com", true),
        ("https://user:password@example.com/", "example.com", true), ("https://example.com@example.org/", "example.com", false), ("https://example.org/@example.com", "example.com", false),
        ("https://example.org?@example.com", "example.com", false), ("https://example.org#@example.com", "example.com", false), ("spiffe://example.com/a:b", "example.com", true),
    ]) func identifiers(name: String, base: String, isInside: Bool) throws {
        for isCritical in [true, false] {
            #expect(try verdict(permitted: [Self.uri(base)], isCritical: isCritical, [Self.uri(name)]) == (isInside ? nil : violation))
            #expect(try verdict(excluded: [Self.uri(base)], isCritical: isCritical, [Self.uri(name)]) == (isInside ? violation : nil))
        }
        #expect(try verdict(permitted: [Self.uri(base)], [Self.mail("a@example.org")]) == nil)
    }

    /// Without a host, or with an address for one, or something that may be read in two ways: refused as soon as there's a constraint.
    @Test(arguments: ["urn:x:y", "https:/example.com/", "https:///x", "example.com", "", "https://192.0.2.1/", "https://[2001:db8::1]/", "https://example.com\\@example.org/", "https://exa mple.com/",
                      "https://example.com./", "https://example.com\0.example.org/", "://", "https://example.org:80:example.com/", "https://example.org:80x/"]) func identifiersWithoutHost(_ name: String) throws {
        #expect(try verdict(permitted: [Self.uri("example.com")], [Self.uri(name)]) == violation)
        #expect(try verdict(excluded: [Self.uri("example.net")], [Self.uri(name)]) == violation)
        #expect(try verdict(permitted: [localhost], [Self.uri(name)]) == nil)
    }

    // MARK: The others

    /// Kinds of names that aren't compared: refused where there is one that a constraint is on, and only there.
    @Test func otherKinds() throws {
        func other(_ type: String) -> (tag: UInt8, value: [UInt8]) { (0xA0, TestDER.identifier(type) + TestDER.element(0xA0, TestDER.element(0x0C, [0x61]))) }
        let registered: (tag: UInt8, value: [UInt8]) = (0x88, [0x2A, 3]), edi: (tag: UInt8, value: [UInt8]) = (0xA5, TestDER.element(0xA1, TestDER.element(0x0C, [0x61])))
        let x400: (tag: UInt8, value: [UInt8]) = (0xA3, TestDER.element(0x30))
        for isCritical in [true, false] {
            for (constraint, name) in [(other("1.2.3"), other("1.2.3")), (registered, registered), (registered, (0x88, [0x2A, 4])), (edi, edi), (x400, x400), ((0xA0, []), other("1.2.3"))] {
                #expect(try verdict(permitted: [constraint], isCritical: isCritical) == nil)
                #expect(try verdict(permitted: [constraint], isCritical: isCritical, [name]) == .unsupportedCriticalExtension)
                #expect(try verdict(excluded: [constraint], isCritical: isCritical, [name]) == .unsupportedCriticalExtension)
            }
            #expect(try verdict(permitted: [other("1.2.3")], isCritical: isCritical, [other("1.2.4")]) == nil)
            #expect(try verdict(permitted: [registered], isCritical: isCritical, [other("1.2.3"), edi]) == nil)
            // An email address in another form is one all the same.
            #expect(try verdict(permitted: [Self.mail("example.com")], isCritical: isCritical, [other("1.3.6.1.5.5.7.8.9")]) == violation)
            #expect(try verdict(excluded: [Self.mail("example.com")], isCritical: isCritical, [other("1.3.6.1.5.5.7.8.9")]) == violation)
            #expect(try verdict(permitted: [Self.mail("example.com")], isCritical: isCritical, [other("1.2.3")]) == nil)
        }
    }

    /// Several kinds at once, as the CA/Browser Forum's rules have a constrained authority: each is held to.
    @Test func severalKinds() throws {
        let permitted = [localhost, Self.directory(TestDER.name(organization: "Test Org"))], excluded: [(tag: UInt8, value: [UInt8])] = [(0x87, [UInt8](repeating: 0, count: 8)), (0x87, [UInt8](repeating: 0, count: 32))]
        #expect(try verdict(permitted: permitted, excluded: excluded, subject: TestDER.name(organization: "Test Org")) == nil)
        #expect(try verdict(permitted: permitted, excluded: excluded, subject: TestDER.name(organization: "Other")) == violation)
        #expect(try verdict(permitted: permitted, excluded: excluded, subject: TestDER.name(organization: "Test Org"), [(0x82, Array("example.com".utf8))]) == violation)
        #expect(try verdict(permitted: permitted, excluded: excluded, subject: TestDER.name(organization: "Test Org"), [(0x87, [192, 0, 2, 1])]) == violation)
    }

    @Test func malformedConstraints() throws {
        for base in [[], [0x31, 0], TestDER.name(organization: "x") + [0], [0x30, 2, 0x31, 0], [0x30, 3, 0x31, 0], TestDER.element(0x30, TestDER.element(0x31, TestDER.element(0x30, TestDER.identifier("2.5.4.3"))))] as [[UInt8]] {
            #expect(try verdict(permitted: [Self.directory(base)]) == .malformed)
            #expect(try verdict(permitted: [Self.directory(TestDER.name(organization: "x"))], [Self.directory(base)]) == .malformed)
        }
    }

    /// Names and constraints made to take long: a certificate's worth of each, which would be a hundred million comparisons, or a name that's compared again and again.
    @Test(.timeLimit(.minutes(1))) func hostileNames() throws {
        // Two thousand names and constraints, different in case only at their ends, and attributes of one relative name in the thousands.
        let long = String(repeating: "a ", count: 200)
        let names = (0..<300).map { Self.directory(TestDER.name(organization: long + "X\($0)")) }
        #expect(try verdict(permitted: (0..<300).map { Self.directory(TestDER.name(organization: long + "Y\($0)")) }, names) == violation)
        let wide = TestDER.relativeNames((0..<3000).map { Self.attribute(Self.organization, "N\($0)") }), other = TestDER.relativeNames((0..<3000).map { Self.attribute(Self.organization, "n\($0)") })
        #expect(try verdict(excluded: [Self.directory(wide)], subject: other) == violation)
        #expect(try verdict(permitted: [Self.directory(wide)], subject: other) == violation)
        let mail = Self.mail("a@" + String(repeating: "a", count: 60000))
        #expect(try verdict(excluded: Array(repeating: Self.mail("example.com"), count: 3000), [mail]) == violation)
    }

    /// One long constraint, and thousands of short names of another kind, or of its own: read for each of them it took a second a path, and there were seven paths.
    @Test(.timeLimit(.minutes(1))) func longConstraint() throws {
        let names = (0..<3000).map { _ in (tag: UInt8(0x82), value: Array("*.a".utf8)) }
        let wide = Self.directory(TestDER.relativeNames((0..<4000).map { Self.attribute(Self.organization, "N\($0)") }))
        // (A handful of comparisons for each name, and none for the constraint's length.)
        #expect(try verdict(excluded: [wide], names) == nil)
        #expect(try verdict(excluded: [(0x82, Array(String(repeating: "a", count: 60000).utf8))], names) == violation)
    }

    /// An attribute twice in one relative name isn't the name with it once: neither permitted by that, nor around its exclusion.
    @Test func attributesTwice() throws {
        let once = TestDER.relativeNames([Self.attribute(Self.organization, "a")]), twice = TestDER.relativeNames([Self.attribute(Self.organization, "a"), Self.attribute(Self.organization, "A")])
        for (base, subject) in [(once, twice), (twice, once)] {
            #expect(try verdict(permitted: [Self.directory(base)], subject: subject) == violation)
            #expect(try verdict(excluded: [Self.directory(base)], subject: subject) == violation)
        }
        #expect(try verdict(permitted: [Self.directory(twice)], subject: TestDER.relativeNames([Self.attribute(Self.organization, "A"), Self.attribute(Self.organization, "a")])) == nil)
    }
}

@Suite struct CriticalExtensionTests {
    private static func verdict(_ authority: [[UInt8]], server: [[UInt8]] = []) throws -> CertificateError? {
        try BytesTLSTests.verdict(authority) { [$0.server(TestDER.name(common: "x"), [TestDER.alternativeNames([localhost])] + server)] }
    }

    /// Policies' extensions, critical, are passed over, whatever is in them, as by curl; no other that isn't known.
    @Test(arguments: [("2.5.29.32", true), ("2.5.29.33", true), ("2.5.29.36", true), ("2.5.29.54", true), ("2.5.29.16", false), ("2.5.29.18", false), ("2.5.29.31", false), ("2.5.29.46", false), ("1.2.3.4", false)])
    func critical(identifier: String, isPassedOver: Bool) throws {
        let isTrue: [UInt8] = [1, 1, 0xFF], expected: CertificateError? = isPassedOver ? nil : .unsupportedCriticalExtension
        for value in [TestDER.element(0x30, TestDER.element(0x30, TestDER.identifier("2.5.29.32.0"))), [], [0xFF]] as [[UInt8]] {
            #expect(try Self.verdict([TestDER.extension(identifier, critical: isTrue, value)]) == expected)
            #expect(try Self.verdict([], server: [TestDER.extension(identifier, critical: isTrue, value)]) == expected)
            #expect(try Self.verdict([TestDER.extension(identifier, value)]) == nil)
        }
        // Beside one that isn't known, or twice.
        #expect(try Self.verdict([TestDER.extension(identifier, critical: isTrue, []), TestDER.extension("1.2.3.5", critical: isTrue, [])]) == .unsupportedCriticalExtension)
        #expect(try Self.verdict([TestDER.extension(identifier, critical: isTrue, []), TestDER.extension(identifier, critical: isTrue, [])]) == .malformed)
    }

    /// `cA` and `critical` written out as FALSE are what they say: no authority, and not critical.
    @Test func writtenDefaults() throws {
        let isFalse: [UInt8] = [1, 1, 0]
        #expect(try Self.verdict([], server: [TestDER.extension("2.5.29.19", critical: isFalse, TestDER.element(0x30, isFalse))]) == nil)
        #expect(try Self.verdict([TestDER.extension("1.2.3.4", critical: isFalse, [])], server: [TestDER.extension("1.2.3.4", critical: isFalse, [])]) == nil)
        // Below a certificate that says so.
        let middle = root.authority(TestDER.name(organization: "A"))
        let key = P256.PrivateKey(), notAuthority = middle.issue(TestDER.name(organization: "B"), key.publicKey.derRepresentation, [TestDER.extension("2.5.29.19", TestDER.element(0x30, isFalse))])
        let chain = [middle.server(TestDER.name(organization: "x"), [TestDER.alternativeNames([localhost])]), notAuthority]
        #expect(try CertificateVerifier(trustStore: TrustStore(der: [root.certificate])).verdict(chain + [middle.certificate]) == nil)
        #expect(try CertificateVerifier(trustStore: TrustStore(der: [notAuthority])).verdict([TestAuthority(root: TestDER.name(organization: "B")).server(TestDER.name(), [TestDER.alternativeNames([localhost])])]) == .notCertificateAuthority)
    }
}

extension CertificateVerifier {
    /// The verdict on a chain for `localhost`.
    func verdict(_ chain: [[UInt8]], unixTime: Int = time) -> CertificateError? {
        let host = Array("localhost".utf8)
        do throws(CertificateError) {
            _ = try verify(chain: chain, host: host.span.bytes, unixTime: unixTime)
            return nil
        } catch { return error }
    }
}
