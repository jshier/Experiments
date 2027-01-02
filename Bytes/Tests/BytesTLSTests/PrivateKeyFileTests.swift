import Bytes
import BytesCrypto
import BytesTestSupport
import BytesTLS
import Foundation
import Testing

/// Private keys as OpenSSL writes them, in the clear and encrypted (`Tools/test-data generate tls-certificates`).
@Suite struct PrivateKeyFileTests {
    struct File: Sendable, CustomTestStringConvertible {
        let name: String, algorithm: String, password: String, publicKey: [UInt8]
        var testDescription: String { name }

        static let all: [File] = {
            guard let file = try? TestData.file(set: "tls-certificates", name: "keys.tsv"), let rows = try? TabSeparated.rows(contentsOf: file, droppingHeader: true) else { return [] }
            return rows.compactMap { row in row.count == 4 ? File(name: row[0], algorithm: row[1], password: row[2], publicKey: hex(row[3])) : nil }
        }()

        func text() throws -> [UInt8] { try [UInt8](Data(contentsOf: TestData.file(set: "tls-certificates", name: "keys/\(name).pem"))) }
    }

    @Test func filesAreThere() { #expect(File.all.count > 30) }

    @Test(arguments: File.all) func reads(_ file: File) throws {
        let text = try file.text(), password = Array(file.password.utf8)
        let key = try file.password.isEmpty ? TLSClientIdentity.PrivateKey(pem: text.span.bytes) : TLSClientIdentity.PrivateKey(pem: text.span.bytes, password: password.span.bytes)
        let publicKey: [UInt8] = switch key.publicKey {
        case let .p256(key): key.derRepresentation
        case let .p384(key): key.derRepresentation
        case let .p521(key): key.derRepresentation
        case let .ed25519(key): hex("302a300506032b6570032100") + key.rawRepresentation
        case let .rsa(key): key.derRepresentation
        case .largeRSA: [] // Nobody signs with one here.
        }
        #expect(publicKey == file.publicKey)
        guard !file.password.isEmpty else { return }
        #expect(throws: BytesError.mismatch) { _ = try PrivateKeyPEM.decode(text.span.bytes, password: nil) }
        // Nearly always a mismatch: one wrong password in thousands decrypts to something that begins like a key.
        let wrong = Array("wrong".utf8)
        #expect(throws: BytesError.self) { _ = try TLSClientIdentity.PrivateKey(pem: text.span.bytes, password: wrong.span.bytes) }
    }

    /// Cut or changed anywhere, a file is refused, not a crash. (A change in the ciphertext, or the padding, can leave a key.)
    @Test(arguments: ["aes-256-cbc-hmacWithSHA256", "aes-128-cbc-scrypt", "aes-192-cbc-old", "ed25519-pkcs8"]) func damaged(_ name: String) throws {
        let file = try #require(File.all.first { $0.name == name }), text = try file.text(), password = Array(file.password.utf8)
        for end in 0..<text.count - 2 {
            let cut = Array(text.prefix(end))
            #expect(throws: BytesError.self) { _ = try PrivateKeyPEM.decode(cut.span.bytes, password: password.span.bytes) }
        }
        // Not where the cost is (iterations, N, r, p): only the characters of the armour and the first line are changed.
        for index in 0..<min(text.count, 40) {
            var changed = text
            changed[index] ^= 0x04
            _ = try? PrivateKeyPEM.decode(changed.span.bytes, password: password.span.bytes)
        }
    }

    /// Costs nobody means are refused before the work.
    @Test func hostileCosts() {
        // PBES2 with PBKDF2 and 2,147,483,647 iterations, then with scrypt and N = 2³⁰.
        let iterations = hex("304406092a864886f70d01050d303730") + hex("1706092a864886f70d01050c300a0404000000000202") + hex("7fff")
        #expect(throws: BytesError.self) { _ = try PrivateKeyPEM.decrypt(iterations.span.bytes, password: iterations.span.bytes) }
        func der(_ tag: UInt8, _ contents: [UInt8]...) -> [UInt8] { [tag, UInt8(contents.joined().count)] + contents.joined() }
        let cipher = der(0x30, der(0x06, hex("60864801650304012a")), der(0x04, [UInt8](repeating: 0, count: 16)))
        for derivation in [
            der(0x30, der(0x06, hex("2a864886f70d01050c")), der(0x30, der(0x04, [1, 2]), der(0x02, hex("7fffffff")))),
            der(0x30, der(0x06, hex("2b06010401da47040b")), der(0x30, der(0x04, [1, 2]), der(0x02, hex("40000000")), der(0x02, [8]), der(0x02, [1]))),
            // Each allowed alone: 2²² · 128 bytes of memory, and 2²⁴ blocks of work.
            der(0x30, der(0x06, hex("2b06010401da47040b")), der(0x30, der(0x04, [1, 2]), der(0x02, hex("080000")), der(0x02, [8]), der(0x02, [1]))),
            der(0x30, der(0x06, hex("2b06010401da47040b")), der(0x30, der(0x04, [1, 2]), der(0x02, hex("040000")), der(0x02, [8]), der(0x02, [8]))),
        ] {
            let info = der(0x30, der(0x30, der(0x06, hex("2a864886f70d01050d")), der(0x30, derivation, cipher)), der(0x04, [UInt8](repeating: 0, count: 16)))
            #expect(throws: BytesError.limitExceeded) { _ = try PrivateKeyPEM.decrypt(info.span.bytes, password: info.span.bytes) }
        }
    }

    /// PKCS #8 inside PKCS #8, as deep as a small file goes: refused, not followed.
    @Test func nestedKeys() {
        func der(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
            [tag] + (contents.count < 128 ? [UInt8(contents.count)] : [0x82, UInt8(contents.count >> 8), UInt8(contents.count & 0xFF)]) + contents
        }
        let algorithm = hex("300d06092a864886f70d0101010500")
        var key: [UInt8] = []
        for _ in 0..<2000 { key = der(0x30, [2, 1, 0] + algorithm + der(0x04, key)) }
        #expect(throws: BytesError.self) { _ = try RSA.PrivateKey(derRepresentation: key.span.bytes) }
        #expect(throws: BytesError.self) { _ = try TLSClientIdentity.PrivateKey(derRepresentation: key.span.bytes) }
    }
}
