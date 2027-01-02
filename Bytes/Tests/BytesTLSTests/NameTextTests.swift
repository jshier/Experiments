import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLSTestSupport
import Foundation
import Testing

// Names and times as OpenSSL writes them: what it says itself of certificates made here, and what it said once.

/// OpenSSL proper, 3 or later, if it's here: macOS's own is LibreSSL.
private let openSSL: String? = ExternalTool.locate("openssl").flatMap { path in
    (try? ExternalTool.output(path, ["version"])).flatMap { String(decoding: $0, as: UTF8.self).hasPrefix("OpenSSL ") ? path : nil }
}

@Suite struct NameTextTests {
    /// Values with every separator, quote, and blank where they matter; control characters; every string type; what isn't text; and types few names have.
    private static let names: [[UInt8]] = {
        func text(_ value: String, _ type: String = "2.5.4.11") -> [UInt8] { TestDER.attribute(type, Array(value.utf8)) }
        let values = ["Test, Org", "a+b", "a;b", "a<b", "a>b", "a=b", "a\"b", "a\\b", " blank", "blank ", " ", "#hash", "#", "a#b", "a b", "", "tab\tend", "\u{7F}\u{1B}[1m\0", "Büro + Söhne", "日本", "\u{1F600}", "\"", "a/b'(c)*:?"]
        var names = values.map { TestDER.relativeNames([text($0)]) }
        names.append(TestDER.relativeNames([text("DE", "2.5.4.6")], [text("a"), text("b"), text("c", "2.5.4.3")], [text("x", "1.2.3.4")], [text("y")]))
        let types = ["2.5.4.4", "2.5.4.5", "2.5.4.7", "2.5.4.8", "2.5.4.9", "2.5.4.10", "2.5.4.12", "2.5.4.13", "2.5.4.15", "2.5.4.16", "2.5.4.17", "2.5.4.18", "2.5.4.19", "2.5.4.20",
                     "2.5.4.41", "2.5.4.42", "2.5.4.43", "2.5.4.44", "2.5.4.45", "2.5.4.46", "2.5.4.51", "2.5.4.65", "2.5.4.72", "2.5.4.97", "1.2.840.113549.1.9.1", "1.2.840.113549.1.9.2",
                     "1.2.840.113549.1.9.8", "0.9.2342.19200300.100.1.1", "0.9.2342.19200300.100.1.3", "0.9.2342.19200300.100.1.25", "1.3.6.1.4.1.311.60.2.1.1", "1.3.6.1.4.1.311.60.2.1.2",
                     "1.3.6.1.4.1.311.60.2.1.3", "2.5.4.3", "2.999.1"]
        for type in types { names.append(TestDER.relativeNames([text("v", type)])) }
        // (OpenSSL doesn't read a certificate with a VisibleString in a name, or something that's no string but a BIT STRING or SEQUENCE.)
        for (tag, value) in [(0x13, [0x41]), (0x16, [0x41, 0x2C]), (0x14, [0xFC, 0x41]), (0x12, [0x31, 0x20]), (0x1E, [0, 0xFC, 0x65, 0xE5]), (0x1C, [0, 1, 0xF6, 0]),
                             (0x03, [0, 1]), (0x30, [0x0C, 1, 0x41])] as [(UInt8, [UInt8])] {
            names.append(TestDER.relativeNames([TestDER.attribute("2.5.4.11", value, tag: tag)]))
        }
        return names
    }()

    @Test(.enabled(if: openSSL != nil, "needs OpenSSL")) func asOpenSSL() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let root = TestAuthority(root: TestDER.name(common: "Root"))
        for (index, name) in Self.names.enumerated() {
            let certificate = root.server(name, [TestDER.alternativeNames([(0x82, [0x61])])]), file = directory.url.appending(path: "\(index).der")
            try Data(certificate).write(to: file)
            let parsed = try X509Certificate(derEncoded: certificate.span.bytes)
            func said(_ options: String) throws -> String {
                let output = try ExternalTool.output(openSSL!, ["x509", "-inform", "DER", "-in", file.path(percentEncoded: false), "-noout", "-subject", "-nameopt", options])
                return String(String(decoding: output, as: UTF8.self).dropFirst("subject=".count).prefix { $0 != "\n" })
            }
            #expect(try parsed.subject.text(.commas) == said("oneline"))
            #expect(try parsed.subject.text(.semicolons) == said("esc_2253,esc_ctrl,use_quote,utf8,dump_nostr,dump_der,sep_semi_plus_space,sname"))
        }
    }

    /// What curl 8.24 said of one (`review2/verbose-certificate.txt`, `certs-writeout.txt`), where there's no OpenSSL to ask.
    @Test func examples() throws {
        func text(_ value: String, _ type: String) -> [UInt8] { TestDER.attribute(type, Array(value.utf8)) }
        let der = TestDER.relativeNames(
            [text("DE", "2.5.4.6")], [text("Büro + Söhne GmbH", "2.5.4.10")], [text("a,b;c=d<e>", "2.5.4.11")], [text(" blank first", "2.5.4.11")],
            [text("#hash", "2.5.4.11"), text("multi", "2.5.4.11")], [text("odd", "2.3.4")], [text("*.names.test", "2.5.4.3")]
        )
        let certificate = TestAuthority(root: TestDER.name(common: "Root")).server(der, [TestDER.alternativeNames([(0x82, [0x61])])]), parsed = try X509Certificate(derEncoded: certificate.span.bytes)
        #expect(parsed.subject.text(.semicolons) == ##"C=DE; O="Büro + Söhne GmbH"; OU="a,b;c=d<e>"; OU=" blank first"; OU="#hash" + OU=multi; 2.3.4=odd; CN=*.names.test"##)
        #expect(parsed.subject.text(.commas)
            == ##"C = DE, O = "B\C3\BCro + S\C3\B6hne GmbH", OU = "a,b;c=d<e>", OU = " blank first", OU = "#hash" + OU = multi, 2.3.4 = odd, CN = *.names.test"##)
        #expect(parsed.issuer.text(.semicolons) == "CN=Root")
        #expect(parsed.notBefore.text == "Jan  1 00:00:00 2026 GMT" && parsed.notAfter.text == "Jan  1 00:00:00 2036 GMT")
        #expect(X509Time(year: 2027, month: 12, day: 30, hour: 3, minute: 4, second: 5).text == "Dec 30 03:04:05 2027 GMT")
        #expect(parsed.signatureAlgorithm.algorithmName == "ecdsa-with-SHA256" && parsed.publicKeyAlgorithm.algorithmName == "id-ecPublicKey" && parsed.namedCurve?.algorithmName == "prime256v1")
        #expect([UInt8](copying: parsed.serialNumber) == [1])
    }

    @Test(arguments: ServerIdentity.Kind.allCases) func keySizes(_ kind: ServerIdentity.Kind) throws {
        let der = ServerIdentity.all[kind]!.certificate, size = switch kind {
        case .p256, .ed25519: 256
        case .p384: 384
        case .p521: 521
        default: 2048
        }
        #expect(try X509Certificate(derEncoded: der.span.bytes).publicKeyBitCount == size)
    }
}
