import Bytes
import BytesCrypto
import BytesTestSupport
import Crypto
import Foundation
import Testing

// Ed25519: RFC 8032's vectors, every one of Wycheproof's, random keys and messages against CryptoKit both ways, encodings
// that must be refused, the tables, and X.509 certificates OpenSSL made and malformed ones made here.

private func publicKey(_ bytes: [UInt8]) throws(BytesError) -> Ed25519.PublicKey { try Ed25519.PublicKey(rawRepresentation: bytes.span.bytes) }
private func privateKey(_ bytes: [UInt8]) throws(BytesError) -> Ed25519.PrivateKey { try Ed25519.PrivateKey(rawRepresentation: bytes.span.bytes) }

private extension Ed25519.PublicKey {
    func accepts(_ signature: [UInt8], for message: [UInt8]) -> Bool { isValidSignature(signature.span.bytes, for: message.span.bytes) }
}

private extension Ed25519.PrivateKey {
    func sign(_ message: [UInt8]) -> [UInt8] { signature(for: message.span.bytes).array }
}

/// The base point's order, little-endian.
private let order = hex("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010")

/// a + b, 32 bytes each, little-endian.
private func sum(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
    var carry = 0
    return zip(a, b).map { x, y in
        carry += Int(x) + Int(y)
        defer { carry >>= 8 }
        return UInt8(carry & 0xFF)
    }
}

private func randomBytes(_ count: Int, using generator: inout SplitMix64) -> [UInt8] {
    (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
}

struct RFCVector: Sendable, CustomTestStringConvertible {
    let name, seed, publicKey, message, signature: String
    var testDescription: String { name }

    /// RFC 8032, 7.1.
    static let all = [
        RFCVector(
            name: "1",
            seed: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
            publicKey: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
            message: "",
            signature: "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
        ),
        RFCVector(
            name: "2",
            seed: "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
            publicKey: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
            message: "72",
            signature: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"
        ),
        RFCVector(
            name: "3",
            seed: "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
            publicKey: "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
            message: "af82",
            signature: "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"
        ),
        RFCVector(
            name: "1024",
            seed: "f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5",
            publicKey: "278117fc144c72340f67d0f2316e8386ceffbf2b2428c9c51fef7c597f1d426e",
            message: """
            08b8b2b733424243760fe426a4b54908632110a66c2f6591eabd3345e3e4eb98fa6e264bf09efe12ee50f8f54e9f77b1e355f6c50544e23fb1433ddf73be84d8\
            79de7c0046dc4996d9e773f4bc9efe5738829adb26c81b37c93a1b270b20329d658675fc6ea534e0810a4432826bf58c941efb65d57a338bbd2e26640f89ffbc\
            1a858efcb8550ee3a5e1998bd177e93a7363c344fe6b199ee5d02e82d522c4feba15452f80288a821a579116ec6dad2b3b310da903401aa62100ab5d1a36553e\
            06203b33890cc9b832f79ef80560ccb9a39ce767967ed628c6ad573cb116dbefefd75499da96bd68a8a97b928a8bbc103b6621fcde2beca1231d206be6cd9ec7\
            aff6f6c94fcd7204ed3455c68c83f4a41da4af2b74ef5c53f1d8ac70bdcb7ed185ce81bd84359d44254d95629e9855a94a7c1958d1f8ada5d0532ed8a5aa3fb2\
            d17ba70eb6248e594e1a2297acbbb39d502f1a8c6eb6f1ce22b3de1a1f40cc24554119a831a9aad6079cad88425de6bde1a9187ebb6092cf67bf2b13fd65f270\
            88d78b7e883c8759d2c4f5c65adb7553878ad575f9fad878e80a0c9ba63bcbcc2732e69485bbc9c90bfbd62481d9089beccf80cfe2df16a2cf65bd92dd597b07\
            07e0917af48bbb75fed413d238f5555a7a569d80c3414a8d0859dc65a46128bab27af87a71314f318c782b23ebfe808b82b0ce26401d2e22f04d83d1255dc51a\
            ddd3b75a2b1ae0784504df543af8969be3ea7082ff7fc9888c144da2af58429ec96031dbcad3dad9af0dcbaaaf268cb8fcffead94f3c7ca495e056a9b47acdb7\
            51fb73e666c6c655ade8297297d07ad1ba5e43f1bca32301651339e22904cc8c42f58c30c04aafdb038dda0847dd988dcda6f3bfd15c4b4c4525004aa06eeff8\
            ca61783aacec57fb3d1f92b0fe2fd1a85f6724517b65e614ad6808d6f6ee34dff7310fdc82aebfd904b01e1dc54b2927094b2db68d6f903b68401adebf5a7e08\
            d78ff4ef5d63653a65040cf9bfd4aca7984a74d37145986780fc0b16ac451649de6188a7dbdf191f64b5fc5e2ab47b57f7f7276cd419c17a3ca8e1b939ae49e4\
            88acba6b965610b5480109c8b17b80e1b7b750dfc7598d5d5011fd2dcc5600a32ef5b52a1ecc820e308aa342721aac0943bf6686b64b2579376504ccc493d97e\
            6aed3fb0f9cd71a43dd497f01f17c0e2cb3797aa2a2f256656168e6c496afc5fb93246f6b1116398a346f1a641f3b041e989f7914f90cc2c7fff357876e506b5\
            0d334ba77c225bc307ba537152f3f1610e4eafe595f6d9d90d11faa933a15ef1369546868a7f3a45a96768d40fd9d03412c091c6315cf4fde7cb68606937380d\
            b2eaaa707b4c4185c32eddcdd306705e4dc1ffc872eeee475a64dfac86aba41c0618983f8741c5ef68d3a101e8a3b8cac60c905c15fc910840b94c00a0b9d0
            """,
            signature: "0aab4c900501b3e24d7cdf4663326a3a87df5e4843b2cbdb67cbf6e460fec350aa5371b1508f9f4528ecea23c436d94b5e8fcd4f681e30a6ac00a9704a188a03"
        ),
        RFCVector(
            name: "SHA(abc)",
            seed: "833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42",
            publicKey: "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf",
            message: """
            ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f
            """,
            signature: "dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b58909351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704"
        ),
    ]
}

@Suite struct Ed25519Tests {
    @Test(arguments: RFCVector.all) func rfc8032(vector: RFCVector) throws {
        let key = try privateKey(hex(vector.seed)), message = hex(vector.message), signature = hex(vector.signature)
        #expect(key.publicKey.rawRepresentation == hex(vector.publicKey))
        #expect(key.sign(message) == signature)
        #expect(try publicKey(hex(vector.publicKey)).accepts(signature, for: message))
        #expect(!key.publicKey.accepts(signature, for: message + [0]))
    }

    // MARK: Wycheproof

    struct Vectors: Decodable {
        struct Group: Decodable {
            struct Key: Decodable { let pk: String }

            let publicKey: Key
            let publicKeyDer: String
            let tests: [Vector]
        }

        struct Vector: Decodable {
            let tcId: Int
            let msg, sig, result: String
        }

        let testGroups: [Group]
    }

    @Test func wycheproof() throws {
        let vectors: Vectors = try BytesCryptoTests.wycheproof("ed25519_test.json", as: Vectors.self)
        var counts: [String: Int] = [:]
        for group in vectors.testGroups {
            let bytes = hex(group.publicKey.pk), der = hex(group.publicKeyDer)
            let key = try publicKey(bytes)
            #expect(try Ed25519.PublicKey(derRepresentation: der.span.bytes) == key)
            let reference = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
            for vector in group.tests {
                let signature = hex(vector.sig), message = hex(vector.msg)
                let accepted = key.accepts(signature, for: message)
                counts[vector.result, default: 0] += 1
                switch vector.result {
                case "valid": #expect(accepted, "#\(vector.tcId)")
                case "invalid": #expect(!accepted, "#\(vector.tcId)")
                default:
                    // Keys of small order, or with a part of small order, and signatures that satisfy the equation without the
                    // cofactor too: valid here, as in CryptoKit.
                    #expect(accepted, "#\(vector.tcId)")
                    #expect(reference.isValidSignature(signature, for: message), "#\(vector.tcId)")
                }
            }
        }
        #expect(counts == ["valid": 117, "invalid": 64, "acceptable": 29])
    }

    // MARK: CryptoKit

    /// Random keys, and messages around SHA-512's block: the same public keys and signatures' validity as CryptoKit's
    /// (its signatures may be randomized), each verifying the other's, and nothing after any one bit changes.
    @Test(arguments: 0..<8) func matchesCryptoKit(round: Int) throws {
        var generator = SplitMix64(seed: 0xED25_5190 + UInt64(round))
        for _ in 0..<16 {
            let seed = randomBytes(32, using: &generator)
            let message = randomBytes(Int.random(in: 0...300, using: &generator), using: &generator)
            let mine = try privateKey(seed), theirs = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            #expect(mine.publicKey.rawRepresentation == Array(theirs.publicKey.rawRepresentation))
            #expect(theirs.publicKey.isValidSignature(mine.sign(message), for: message))
            let signature = try Array(theirs.signature(for: message))
            #expect(mine.publicKey.accepts(signature, for: message))

            var changed = signature
            changed[Int.random(in: 0..<64, using: &generator)] ^= 1 << UInt8.random(in: 0..<8, using: &generator)
            #expect(!mine.publicKey.accepts(changed, for: message))
            if !message.isEmpty {
                var other = message
                other[Int.random(in: 0..<message.count, using: &generator)] ^= 1 << UInt8.random(in: 0..<8, using: &generator)
                #expect(!mine.publicKey.accepts(signature, for: other))
            }
            // Another key: about half of the changed encodings aren't points.
            var otherKey = mine.publicKey.rawRepresentation
            otherKey[Int.random(in: 0..<32, using: &generator)] ^= 1 << UInt8.random(in: 0..<8, using: &generator)
            if let otherKey = try? publicKey(otherKey) {
                #expect(!otherKey.accepts(signature, for: message))
            }
        }
    }

    /// Seeds at the edges: the scalar's reduction and digits.
    @Test func edgeSeeds() throws {
        for byte: UInt8 in [0, 1, 0x7F, 0x80, 0xFF] {
            let seed = [UInt8](repeating: byte, count: 32)
            let theirs = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            #expect(try privateKey(seed).publicKey.rawRepresentation == Array(theirs.publicKey.rawRepresentation))
        }
    }

    // MARK: Encodings

    @Test func representations() throws {
        let key = Ed25519.PrivateKey()
        #expect(try privateKey(key.rawRepresentation).publicKey == key.publicKey)
        #expect(Ed25519.PrivateKey().publicKey != key.publicKey)
        #expect(key.withRawRepresentation { $0.byteCount } == 32)
        for count in [0, 31, 33, 64] {
            let wrong = [UInt8](repeating: 1, count: count)
            #expect(throws: BytesError.invalidValue) { _ = try publicKey(wrong) }
            #expect(throws: BytesError.invalidValue) { _ = try privateKey(wrong) }
        }
    }

    @Test func signatureLengths() {
        let key = Ed25519.PrivateKey(), message = Array("message".utf8)
        let signature = key.sign(message)
        #expect(key.publicKey.accepts(signature, for: message))
        for count in [0, 1, 31, 32, 63] {
            #expect(!key.publicKey.accepts(Array(signature.prefix(count)), for: message))
        }
        #expect(!key.publicKey.accepts(signature + [0], for: message))
        #expect(!key.publicKey.accepts([0] + signature, for: message))
    }

    /// S + L is the same scalar, and must be refused: signatures would have two forms. L itself, for S = 0, too.
    @Test func largeS() throws {
        let key = Ed25519.PrivateKey(), message = Array("message".utf8)
        let signature = key.sign(message)
        #expect(!key.publicKey.accepts(signature.prefix(32) + sum(Array(signature.suffix(32)), order), for: message))
        #expect(!key.publicKey.accepts(signature.prefix(32) + [UInt8](repeating: 0xFF, count: 32), for: message))
        // The identity as key and R: [S]B is the identity for S = 0, and for S = L were it taken.
        let identity = [1] + [UInt8](repeating: 0, count: 31)
        #expect(try publicKey(identity).accepts(identity + [UInt8](repeating: 0, count: 32), for: message))
        #expect(try !publicKey(identity).accepts(identity + order, for: message))
    }

    /// RFC 8032, 5.1.3: y from p to 2²⁵⁵ − 1, x = 0 with a sign, and y without a point.
    @Test func refusedPoints() throws {
        for low: UInt8 in 0xED...0xFF {
            for top: UInt8 in [0x7F, 0xFF] {
                let encoding = [low] + [UInt8](repeating: 0xFF, count: 30) + [top]
                #expect(throws: BytesError.invalidValue, "y = p + \(low - 0xED)") { _ = try publicKey(encoding) }
            }
        }
        let one = [1] + [UInt8](repeating: 0, count: 30), minusOne = [0xEC] + [UInt8](repeating: 0xFF, count: 30)
        #expect(throws: Never.self) { _ = try publicKey(one + [0]) }
        #expect(throws: BytesError.invalidValue) { _ = try publicKey(one + [0x80]) }
        #expect(throws: Never.self) { _ = try publicKey(minusOne + [0x7F]) }
        #expect(throws: BytesError.invalidValue) { _ = try publicKey(minusOne + [0xFF]) }
        #expect(throws: BytesError.invalidValue) { _ = try publicKey([2] + [UInt8](repeating: 0, count: 31)) }
        // R isn't decoded, but only the canonical encoding matches: the identity's as y = p + 1, or with x's sign.
        let zero = [UInt8](repeating: 0, count: 32), key = try publicKey(one + [0])
        #expect(!key.accepts([0xEE] + [UInt8](repeating: 0xFF, count: 30) + [0x7F] + zero, for: []))
        #expect(!key.accepts(one + [0x80] + zero, for: []))
    }

    @Test func tables() {
        #expect(Ed25519Tables.literalOddMultiples == Ed25519Tables.oddMultiples)
        let comb = Ed25519Tables.literalComb
        #expect(comb == Ed25519Tables.comb)
        // What negating an entry's third part without a borrow needs of its lowest limb.
        #expect(stride(from: 8, to: comb.count, by: 12).allSatisfy { comb[$0] <= .max - 37 })
    }

    /// The comb against verification's digits: scalars at the edges (0, 1, 2, L − 1, L − 2, the halves of L, single bits, runs of ones), and random ones.
    @Test func combAgainstCombination() {
        let order: [UInt64] = [0x5812_631A_5CF5_D3ED, 0x14DE_F9DE_A2F7_9CD6, 0, 0x1000_0000_0000_0000]
        var scalars: [[UInt64]] = [[0, 0, 0, 0], [1, 0, 0, 0], [2, 0, 0, 0], [3, 0, 0, 0], [.max, .max, .max, .max >> 4], [.max - 1, .max, .max, .max >> 4]]
        for less: UInt64 in 1...4 {
            scalars.append([order[0] - less, order[1], order[2], order[3]])
        }
        for more: UInt64 in 0...1 { // (L − 1) / 2 and (L + 1) / 2
            scalars.append([(order[0] >> 1 | order[1] << 63) + more, order[1] >> 1, 0, order[3] >> 1])
        }
        for bit in 0..<252 {
            var single: [UInt64] = [0, 0, 0, 0], ones = single
            single[bit / 64] = 1 << UInt64(bit % 64)
            for lower in 0...bit { ones[lower / 64] |= 1 << UInt64(lower % 64) }
            scalars += [single, ones]
        }
        var generator = SplitMix64(seed: 0xED25)
        for _ in 0..<500 {
            scalars.append([generator.next(), generator.next(), generator.next(), generator.next() >> 4])
        }
        for k in scalars {
            let (comb, reference) = Ed25519Tables.checkComb([k[0], k[1], k[2], k[3]])
            #expect((0..<4).allSatisfy { comb[$0] == reference[$0] }, "\(k)")
        }
    }

    // MARK: X.509

    /// Made with OpenSSL 4.1.1 (`req -x509`, `x509 -req`): a self-signed root and a leaf it signed.
    static let certificates = """
    -----BEGIN CERTIFICATE-----
    MIIBGjCBzaADAgECAgEBMAUGAytlcDAcMRowGAYDVQQDDBFFZDI1NTE5IFRlc3Qg
    Um9vdDAgFw0yNjEyMjQwNDQ4MzJaGA8yMDUxMDgxNTA0NDgzMlowHDEaMBgGA1UE
    AwwRRWQyNTUxOSBUZXN0IFJvb3QwKjAFBgMrZXADIQCFF7i4zlPIcvbDKVDj1MG6
    gRHyG3Wc58hw2xP7+cQHnqMyMDAwHQYDVR0OBBYEFDPK5WnksFiedYgEt2KPwaHx
    +AtJMA8GA1UdEwEB/wQFMAMBAf8wBQYDK2VwA0EArasU1wtI7uK2sP30ZUNUCSdH
    V+7fu6g+PpULEfsoe/QB3sHdI/CtkAv6Bcr/wTS919NDLrG1z6k5aZJyzE8VBw==
    -----END CERTIFICATE-----
    -----BEGIN CERTIFICATE-----
    MIIBKDCB26ADAgECAgECMAUGAytlcDAcMRowGAYDVQQDDBFFZDI1NTE5IFRlc3Qg
    Um9vdDAgFw0yNjEyMjQwNDQ4MzJaGA8yMDUxMDgxNTA0NDgzMlowGjEYMBYGA1UE
    AwwPZWQyNTUxOS5leGFtcGxlMCowBQYDK2VwAyEAnJgNwyVeQSG7GroiuqlRXtJD
    qvCjWEGf+o6RtQaSqlWjQjBAMB0GA1UdDgQWBBRElwDFKDI06Og8y6Q/Egagjbb0
    7DAfBgNVHSMEGDAWgBQzyuVp5LBYnnWIBLdij8Gh8fgLSTAFBgMrZXADQQA7lff7
    JlFDNLbN4CUImg+7HGFVQI76fpkAAHaTx6LwguJyh4PIbc44JaafnXFhh0rDDFo+
    cFj1SCRwfjpVrZcI
    -----END CERTIFICATE-----
    """
    /// The root's key.
    static let rootSeed = hex("2d3b0155b75c6e7b4316ba8fa7d86ca47aa5853b0c2a512d709a9823fa74edcd")

    @Test func certificateSignatures() throws {
        let ders = try X509Certificate.decodePEM(Self.certificates)
        try #require(ders.count == 2)
        let rootDER = ders[0], leafDER = ders[1]
        let root = try X509Certificate(derEncoded: rootDER.span.bytes), leaf = try X509Certificate(derEncoded: leafDER.span.bytes)
        let isEd25519 = root.signatureAlgorithm == .ed25519 && root.publicKeyAlgorithm == .ed25519
        #expect(isEd25519)
        // (`#expect` can't take a certificate: it's `~Escapable`.)
        let rootByRoot = root.isSigned(by: root), leafByRoot = leaf.isSigned(by: root)
        let rootByLeaf = root.isSigned(by: leaf), leafByLeaf = leaf.isSigned(by: leaf)
        #expect(rootByRoot && leafByRoot)
        #expect(!rootByLeaf && !leafByLeaf)
        let key = try privateKey(Self.rootSeed)
        let rootKey = try Ed25519.PublicKey(certificate: root), infoKey = try Ed25519.PublicKey(derRepresentation: root.subjectPublicKeyInfo)
        #expect(rootKey == key.publicKey && infoKey == key.publicKey)
        let signature = key.signature(for: leaf.tbsCertificate).array, leafSignature = bytes(leaf.signature)
        #expect(signature == leafSignature)

        // A bit of the signature (its last 64 bytes), and of the signed part (the serial number, 2).
        for index in [leafDER.count - 64, leafDER.count - 32, leafDER.count - 1] {
            var changed = leafDER
            changed[index] ^= 1
            let isSigned = try X509Certificate(derEncoded: changed.span.bytes).isSigned(by: root)
            #expect(!isSigned, "byte \(index)")
        }
        var changed = leafDER
        let serial = try #require(changed.firstRange(of: [0x02, 0x01, 0x02, 0x30])).lowerBound + 2
        changed[serial] = 3
        let isSigned = try X509Certificate(derEncoded: changed.span.bytes).isSigned(by: root)
        #expect(!isSigned)
    }

    /// Certificates made here: signed rightly, then with parameters in the signature's algorithm or the key's (RFC 8410
    /// allows none), or a key of another length.
    @Test func certificateAlgorithms() throws {
        func tlv(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
            let count = contents.count
            let length = count < 128 ? [UInt8(count)] : count < 256 ? [0x81, UInt8(count)] : [0x82, UInt8(count >> 8), UInt8(count & 0xFF)]
            return [tag] + length + contents
        }
        let key = try privateKey(Self.rootSeed)
        let plain = tlv(0x30, hex("06032b6570")), withNull = tlv(0x30, hex("06032b65700500"))
        func certificate(algorithm: [UInt8], keyAlgorithm: [UInt8], key bytes: [UInt8]) -> [UInt8] {
            let name = tlv(0x30, tlv(0x31, tlv(0x30, hex("0603550403") + tlv(0x0C, Array("Test".utf8)))))
            let validity = tlv(0x30, tlv(0x17, Array("260101000000Z".utf8)) + tlv(0x17, Array("400101000000Z".utf8)))
            let info = tlv(0x30, keyAlgorithm + tlv(0x03, [0] + bytes))
            let tbs = tlv(0x30, tlv(0xA0, tlv(0x02, [2])) + tlv(0x02, [1]) + algorithm + name + validity + name + info)
            return tlv(0x30, tbs + algorithm + tlv(0x03, [0] + key.sign(tbs)))
        }
        func isSelfSigned(_ der: [UInt8]) throws -> Bool {
            let certificate = try X509Certificate(derEncoded: der.span.bytes)
            return certificate.isSigned(by: certificate)
        }
        let raw = key.publicKey.rawRepresentation
        #expect(try isSelfSigned(certificate(algorithm: plain, keyAlgorithm: plain, key: raw)))
        #expect(try !isSelfSigned(certificate(algorithm: withNull, keyAlgorithm: plain, key: raw)))
        #expect(try !isSelfSigned(certificate(algorithm: plain, keyAlgorithm: withNull, key: raw)))
        #expect(try !isSelfSigned(certificate(algorithm: plain, keyAlgorithm: plain, key: raw + [0])))
        #expect(try !isSelfSigned(certificate(algorithm: plain, keyAlgorithm: tlv(0x30, hex("06032b656e")), key: raw))) // X25519
        for (info, isValid) in [(plain, true), (withNull, false), (tlv(0x30, hex("06032b656e")), false)] {
            let der = tlv(0x30, info + tlv(0x03, [0] + raw))
            #expect(((try? Ed25519.PublicKey(derRepresentation: der.span.bytes)) != nil) == isValid)
        }
    }
}
