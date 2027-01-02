import Bytes
package import BytesCrypto
import BytesTestSupport

// Certificates made and signed here, for what OpenSSL's command line doesn't write: names in every string type, constraints on every kind of name, and
// values that aren't DER.

/// DER, element by element.
package enum TestDER {
    package static func element(_ tag: UInt8, _ contents: [UInt8]...) -> [UInt8] {
        let contents = Array(contents.joined())
        return [tag] + length(contents.count) + contents
    }

    private static func length(_ count: Int) -> [UInt8] {
        guard count > 0x7F else { return [UInt8(count)] }
        var bytes: [UInt8] = [], rest = count
        while rest > 0 {
            bytes.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    package static func identifier(_ dotted: String) -> [UInt8] { try! element(0x06, [UInt8](copying: ASN1ObjectIdentifier(dotted).contents)) }

    /// An attribute of a name, its value in a string type's tag: UTF8String unless told otherwise.
    package static func attribute(_ type: String, _ value: [UInt8], tag: UInt8 = 0x0C) -> [UInt8] { element(0x30, identifier(type), element(tag, value)) }

    /// A name of relative names, each of some attributes.
    package static func relativeNames(_ relativeNames: [[UInt8]]...) -> [UInt8] { element(0x30, Array(relativeNames.map { element(0x31, Array($0.joined())) }.joined())) }

    /// `/O=…/CN=…`, without what's nil.
    package static func name(organization: String? = nil, common: String? = nil) -> [UInt8] {
        element(0x30, Array([("2.5.4.10", organization), ("2.5.4.3", common)].compactMap { type, value in value.map { element(0x31, attribute(type, Array($0.utf8))) } }.joined()))
    }

    package static func `extension`(_ identifier: String, critical: [UInt8] = [], _ value: [UInt8]) -> [UInt8] {
        element(0x30, self.identifier(identifier), critical, element(0x04, value))
    }

    /// A name constraints extension: each item a `GeneralName`'s tag and contents, and what follows it (`minimum`, `maximum`).
    package static func constraints(
        permitted: [(tag: UInt8, value: [UInt8])] = [], excluded: [(tag: UInt8, value: [UInt8])] = [], isCritical: Bool = true, after: [UInt8] = []
    ) -> [UInt8] {
        var lists: [UInt8] = []
        for (tag, items) in [(0xA0, permitted), (0xA1, excluded)] as [(UInt8, [(tag: UInt8, value: [UInt8])])] where !items.isEmpty {
            lists += element(tag, Array(items.map { element(0x30, element($0.tag, $0.value), after) }.joined()))
        }
        return self.extension("2.5.29.30", critical: isCritical ? [1, 1, 0xFF] : [], element(0x30, lists))
    }

    package static func alternativeNames(_ names: [(tag: UInt8, value: [UInt8])]) -> [UInt8] {
        self.extension("2.5.29.17", element(0x30, Array(names.map { element($0.tag, $0.value) }.joined())))
    }

    /// Basic constraints of an authority, critical.
    package static var isAuthority: [UInt8] { self.extension("2.5.29.19", critical: [1, 1, 0xFF], [0x30, 3, 1, 1, 0xFF]) }

    /// A key usage with `bits`, `digitalSignature` the first of them.
    package static func keyUsage(_ bits: UInt16) -> [UInt8] {
        // (Nine bits: two bytes, and DER has no zero bits at the end.)
        let reversed = UInt16((0..<16).reduce(0) { $0 | (Int(bits) >> $1 & 1) << (15 - $1) })
        let bytes = reversed & 0xFF == 0 ? [UInt8(reversed >> 8)] : [UInt8(reversed >> 8), UInt8(reversed & 0xFF)]
        return self.extension("2.5.29.15", critical: [1, 1, 0xFF], element(0x03, [UInt8(bytes.last!.trailingZeroBitCount)] + bytes))
    }
}

/// Who signs certificates: a name and a P-256 key.
package struct TestAuthority {
    package let name: [UInt8]
    package let key: P256.PrivateKey
    /// Its own certificate.
    package private(set) var certificate: [UInt8] = []

    private init(name: [UInt8], key: P256.PrivateKey) { (self.name, self.key) = (name, key) }

    /// A root.
    package init(root name: [UInt8]) {
        self.init(name: name, key: P256.PrivateKey())
        certificate = issue(name, key.publicKey.derRepresentation, [TestDER.isAuthority])
    }

    /// An authority below this one, with `extensions` beside its basic constraints.
    package func authority(_ name: [UInt8], _ extensions: [[UInt8]] = []) -> TestAuthority {
        var other = TestAuthority(name: name, key: P256.PrivateKey())
        other.certificate = issue(name, other.key.publicKey.derRepresentation, [TestDER.isAuthority] + extensions)
        return other
    }

    /// A certificate signed by this authority, valid from 2026 to the end of 2035.
    package func issue(_ subject: [UInt8], _ subjectPublicKeyInfo: [UInt8], _ extensions: [[UInt8]]) -> [UInt8] {
        let algorithm = TestDER.element(0x30, TestDER.identifier("1.2.840.10045.4.3.2"))
        let validity = TestDER.element(0x30, TestDER.element(0x17, Array("260101000000Z".utf8)), TestDER.element(0x17, Array("360101000000Z".utf8)))
        let toBeSigned = TestDER.element(
            0x30, [0xA0, 3, 2, 1, 2], [2, 1, 1], algorithm, name, validity, subject, subjectPublicKeyInfo,
            TestDER.element(0xA3, TestDER.element(0x30, Array(extensions.joined())))
        )
        let signature = key.signature(for: toBeSigned.span.bytes).derRepresentation
        return TestDER.element(0x30, toBeSigned, algorithm, TestDER.element(0x03, [0], signature))
    }

    /// A server's certificate with a key of its own.
    package func server(_ subject: [UInt8], _ extensions: [[UInt8]]) -> [UInt8] { issue(subject, P256.PrivateKey().publicKey.derRepresentation, extensions) }
}
