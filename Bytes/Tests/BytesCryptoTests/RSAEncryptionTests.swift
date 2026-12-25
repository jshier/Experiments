import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

// RSA encryption: Wycheproof's OAEP vectors (swift-crypto's copies), OpenSSL both ways (its defaults, other hashes, a
// label; 1024 to 4096 bits, and sizes that aren't whole bytes), every length a message can have, blocks padded wrong in
// every way there is, raised with the public key alone, and ciphertexts that aren't any. PKCS #1 v1.5's implicit rejection
// gives OpenSSL's messages, byte for byte.

/// A file of Wycheproof's OAEP vectors.
private struct OAEPVectors: Decodable {
    struct Group: Decodable {
        let sha: String
        let mgfSha: String
        let keysize: Int
        let privateKeyPkcs8: String
        let tests: [Vector]
    }

    struct Vector: Decodable {
        let tcId: Int
        let comment: String
        let msg: String
        let ct: String
        let label: String
        let result: String
    }

    let testGroups: [Group]

    static func file(_ name: String) throws -> Self {
        let url = try TestData.file(set: "swift-crypto", name: "Tests/CryptoExtrasVectors/\(name)")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    /// Wycheproof's 2048-bit key, as a fixture where any key does.
    static let key = Result { () throws -> RSA.PrivateKey in
        try RSASigningTests.privateKey(hex(file("rsa_oaep_2048_sha1_mgf1sha1_test.json").testGroups[0].privateKeyPkcs8))
    }
}

/// Whether `openssl` rejects PKCS #1 v1.5's padding implicitly: OpenSSL since 3.2, not LibreSSL.
private let opensslRejectsImplicitly: Bool = {
    guard let openssl = opensslPath, let output = try? ExternalTool.output(openssl, ["version"]) else { return false }
    let words = String(decoding: output, as: UTF8.self).split(separator: " ")
    guard words.count > 1, words[0] == "OpenSSL" else { return false }
    let version = words[1].split(separator: ".").compactMap { Int($0) }
    return version.count >= 2 && (version[0], version[1]) >= (3, 2)
}()

/// A key made by OpenSSL, in files, and what `openssl pkeyutl` does with it.
private struct OpenSSLKey {
    let directory: TemporaryDirectory
    let publicKey: RSA.PublicKey

    init(bits: Int) throws {
        directory = try TemporaryDirectory(prefix: "bytes-rsa-encryption")
        try ExternalTool.run(opensslPath!, ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:\(bits)", "-out", "key.pem"], in: directory.url)
        let pem = try ExternalTool.output(opensslPath!, ["pkey", "-in", "key.pem", "-pubout"], in: directory.url)
        publicKey = try RSA.PublicKey(pemRepresentation: String(decoding: pem, as: UTF8.self))
        #expect(publicKey.modulusBitCount == bits)
    }

    func privateKey() throws -> RSA.PrivateKey {
        try RSA.PrivateKey(pemRepresentation: String(contentsOf: directory.url.appending(path: "key.pem"), encoding: .utf8))
    }

    private func run(_ operation: String, _ padding: RSA.EncryptionPadding, _ input: [UInt8]) throws -> [UInt8] {
        var arguments = ["pkeyutl", operation, "-inkey", "key.pem"]
        func add(_ option: String) { arguments += ["-pkeyopt", option] }
        switch padding {
        case .pkcs1v15: add("rsa_padding_mode:pkcs1")
        case let .oaep(hash, maskHash, label):
            add("rsa_padding_mode:oaep")
            // (SHA-1 is OpenSSL's default: left to it.)
            if hash != .sha1 || maskHash != nil { add("rsa_oaep_md:\(hash)") }
            if let maskHash { add("rsa_mgf1_md:\(maskHash)") }
            if !label.isEmpty { add("rsa_oaep_label:" + hex(label)) }
        }
        let file = "input-\(UUID().uuidString)"
        try Data(input).write(to: directory.url.appending(path: file))
        return try ExternalTool.output(opensslPath!, arguments + ["-in", file], in: directory.url)
    }

    func encrypt(_ message: [UInt8], _ padding: RSA.EncryptionPadding) throws -> [UInt8] { try run("-encrypt", padding, message) }
    func decrypt(_ ciphertext: [UInt8], _ padding: RSA.EncryptionPadding) throws -> [UInt8] { try run("-decrypt", padding, ciphertext) }
}

private extension RSA.PublicKey {
    func encrypted(_ message: [UInt8], _ padding: RSA.EncryptionPadding) throws(BytesError) -> [UInt8] {
        try encrypt(message.span.bytes, padding: padding)
    }

    /// A block as it is, encrypted without padding.
    func raised(_ block: [UInt8]) throws -> [UInt8] {
        let ciphertext = publicOperation(block.span.bytes)
        return try #require(ciphertext)
    }

    /// The longest message, by RFC 8017's sizes; negative if there's none.
    func maximumByteCount(_ padding: RSA.EncryptionPadding) -> Int {
        switch padding {
        case let .oaep(hash, _, _): modulusByteCount - 2 * hash.digestByteCount - 2
        case .pkcs1v15: modulusByteCount - 11
        }
    }
}

private extension RSA.PrivateKey {
    func decrypted(_ ciphertext: [UInt8], _ padding: RSA.EncryptionPadding) throws(BytesError) -> [UInt8] {
        try decrypt(ciphertext.span.bytes, padding: padding).withBytes { bytes in (0..<bytes.byteCount).map { bytes.byte(at: $0) } }
    }
}

@Suite struct RSAEncryptionTests {
    static let paddings: [RSA.EncryptionPadding] = [
        .pkcs1v15, .oaep(hash: .sha1), .oaep(hash: .sha256), .oaep(hash: .sha256, maskHash: .sha1), .oaep(hash: .sha1, maskHash: .sha512),
        .oaep(hash: .sha384), .oaep(hash: .sha512, label: Array("a label".utf8)), .oaep(hash: .sha224, maskHash: .sha384, label: [0]),
    ]

    static func message(_ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ count) } }

    // MARK: Published vectors

    static func check(_ name: String, groups: (Int) -> Bool = { _ in true }) throws -> (decrypted: Int, refused: Int, small: Int) {
        func algorithm(_ name: String) throws -> RSA.DigestAlgorithm { try #require(rsaDigestAlgorithm(name), "\(name)") }
        var counts = (decrypted: 0, refused: 0, small: 0)
        for (index, group) in try OAEPVectors.file(name).testGroups.enumerated() where groups(index) {
            let der = hex(group.privateKeyPkcs8)
            guard group.keysize >= 2048 else {
                #expect(throws: BytesError.invalidValue) { _ = try RSASigningTests.privateKey(der) }
                counts.small += 1
                continue
            }
            let key = try RSASigningTests.privateKey(der)
            for vector in group.tests {
                let padding = try RSA.EncryptionPadding.oaep(hash: algorithm(group.sha), maskHash: algorithm(group.mgfSha), label: hex(vector.label))
                let ciphertext = hex(vector.ct)
                if vector.result == "invalid" {
                    #expect(throws: BytesError.self, "\(vector.tcId): \(vector.comment)") { _ = try key.decrypted(ciphertext, padding) }
                    counts.refused += 1
                } else {
                    #expect(try key.decrypted(ciphertext, padding) == hex(vector.msg), "\(vector.tcId): \(vector.comment)")
                    counts.decrypted += 1
                }
            }
        }
        return counts
    }

    @Test(arguments: ["rsa_oaep_2048_sha1_mgf1sha1_test.json", "rsa_oaep_2048_sha256_mgf1sha256_test.json"])
    func wycheproof(name: String) throws {
        let counts = try Self.check(name)
        #expect(counts.decrypted >= 17 && counts.refused >= 17, "\(counts)")
    }

    /// Every pair of hashes, with labels; the bulk run takes every key.
    @Test func wycheproofHashes() throws {
        let counts = try Self.check("rsa_oaep_misc_test.json") { $0 % 4 == 0 }
        #expect(counts.decrypted > 50 && counts.small > 0, "\(counts)")
    }

    /// What OpenSSL 4.1.1 made with Wycheproof's key: a message, and the one that stands for a ciphertext that isn't PKCS #1 v1.5's (an OAEP one).
    @Test func opensslVectors() throws {
        let key = try OAEPVectors.key.get()
        let good = hex("""
        700eee52d6ca6444cc12eb4eab4650276835755826d2a8209469b5cbf4559c117c1321bd3231074b0e687081883838271b44020522e3b52ce4f25ca80af5a9de\
        778e0761e4ad0f5c6656d468a2b05b1f1ebeb3b6477f32ccf676053924cc97f09f318a81d15e11e0ca754effa6f4f4f2b8e0fd866a5d1f6c7b8008bf5340f805\
        32b4962b3d1d5b5940a5f8441de9df834f11060035c5e6878513a8c4838f44778596d06fd7ff9a952d4d770f9dc3fe40876beca3047216acfabfd9bccd2f6237\
        c91e94b94232fb2284e01d7514f1391f7d067d30922fcca8cd2972fa7b6a2c08e57a71efdd842b101ddae4ccde768c3f13e7556e681c2961be923703cae5d9ba
        """)
        #expect(try key.decrypted(good, .pkcs1v15) == Array(#"{"user":"a","password":"b"}"#.utf8))
        let other = try hex(OAEPVectors.file("rsa_oaep_2048_sha1_mgf1sha1_test.json").testGroups[0].tests[3].ct)
        #expect(try key.decrypted(other, .pkcs1v15) == hex("""
        5f92b8da4ec8ae4dfc2efce4610de2836c36debe455430f4c95f7cf3ffcbb00d4e1989a1c3ab88a674bee1f51f6baa485ecbe4d639e1eb5836a45d4156d9606e\
        1986645c78f15f61ee0e37c821cd657d5c75544887dd73ddfc9adfb48c9e34999a7ffdef187ebf2b42d0dd40676a0f58dfd892edbcbd0fe56682f1ebc41e2f49\
        53ae3e2671c98f586ce42f2a7e63247cb9d5ab43bcdd1500d9fb7850c710b9860f40a8597ff9c8fcf8545e349f68da89afb83c2bbf29be168905471f94ca37b8\
        0014f73e0f3ac3cac7
        """))
    }

    // MARK: OpenSSL

    /// 2050 bits: 257 bytes, the top one 2 bits, and half as many limbs as the arithmetic's next size up.
    @Test(.enabled(if: opensslPath != nil), arguments: [1024, 1030, 2048, 2050, 3072, 4096])
    func openssl(bits: Int) throws {
        let openssl = try OpenSSLKey(bits: bits)
        defer { openssl.directory.remove() }
        // Shorter keys encrypt only.
        let key = bits >= 2048 ? try openssl.privateKey() : nil
        if key == nil { #expect(throws: BytesError.invalidValue) { _ = try openssl.privateKey() } }
        for padding in Self.paddings {
            let maximum = openssl.publicKey.maximumByteCount(padding)
            guard maximum >= 0 else {
                #expect(throws: BytesError.invalidValue) { _ = try openssl.publicKey.encrypted([], padding) }
                continue
            }
            for count in Set([0, min(27, maximum), maximum]) {
                let message = Self.message(count)
                let ours = try openssl.publicKey.encrypted(message, padding)
                #expect(ours.count == openssl.publicKey.modulusByteCount)
                #expect(try openssl.decrypt(ours, padding) == message, "\(padding), \(count) bytes")
                guard let key else { continue }
                #expect(try key.decrypted(openssl.encrypt(message, padding), padding) == message, "\(padding), \(count) bytes")
                #expect(try key.decrypted(ours, padding) == message, "\(padding), \(count) bytes")
            }
            #expect(throws: BytesError.invalidValue) { _ = try openssl.publicKey.encrypted(Self.message(maximum + 1), padding) }
        }
    }

    /// The message that stands for a block padded wrong is the one OpenSSL gives.
    @Test(.enabled(if: opensslRejectsImplicitly, "needs OpenSSL 3.2 or later"), arguments: [2048, 2050, 4096])
    func opensslImplicitRejection(bits: Int) throws {
        let openssl = try OpenSSLKey(bits: bits)
        defer { openssl.directory.remove() }
        let key = try openssl.privateKey()
        for (name, block) in Self.wrongPKCS1Blocks(byteCount: key.publicKey.modulusByteCount) {
            let ciphertext = try key.publicKey.raised(block)
            #expect(try key.decrypted(ciphertext, .pkcs1v15) == openssl.decrypt(ciphertext, .pkcs1v15), "\(name)")
        }
    }

    // MARK: Lengths

    static func checkLengths(_ key: RSA.PrivateKey, _ padding: RSA.EncryptionPadding, _ counts: some Sequence<Int>) throws {
        for count in counts {
            // (A message of zeros and ones too: they're the padding's own bytes.)
            for message in [message(count), [UInt8](repeating: 0, count: count), [UInt8](repeating: 1, count: count)] {
                #expect(try key.decrypted(key.publicKey.encrypted(message, padding), padding) == message, "\(padding), \(count) bytes")
            }
        }
    }

    @Test(arguments: paddings) func lengths(padding: RSA.EncryptionPadding) throws {
        let key = try OAEPVectors.key.get(), maximum = key.publicKey.maximumByteCount(padding)
        try Self.checkLengths(key, padding, [0, 1, 2, maximum - 1, maximum])
        for count in [maximum + 1, maximum + 2, 256, 257, 1000] {
            #expect(throws: BytesError.invalidValue) { _ = try key.publicKey.encrypted(Self.message(count), padding) }
        }
        // Random: never the same twice.
        #expect(try key.publicKey.encrypted([1, 2, 3], padding) != key.publicKey.encrypted([1, 2, 3], padding))
    }

    // MARK: Wrong padding

    /// MGF1 as RFC 8017 writes it.
    static func mask(_ seed: [UInt8], _ count: Int, _ hash: RSA.DigestAlgorithm) -> [UInt8] {
        var output: [UInt8] = [], counter: UInt8 = 0
        while output.count < count {
            output += rsaDigest(seed + [0, 0, 0, counter], hash)
            counter += 1
        }
        return Array(output.prefix(count))
    }

    /// OAEP's block of a data block as it's given, masked.
    static func oaepBlock(_ data: [UInt8], first: UInt8 = 0, _ hash: RSA.DigestAlgorithm, _ maskHash: RSA.DigestAlgorithm) -> [UInt8] {
        let seed = (0..<hash.digestByteCount).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 3) }
        let maskedData = zip(data, mask(seed, data.count, maskHash)).map { $0 ^ $1 }
        let maskedSeed = zip(seed, mask(maskedData, seed.count, maskHash)).map { $0 ^ $1 }
        return [first] + maskedSeed + maskedData
    }

    @Test(arguments: [(RSA.DigestAlgorithm.sha1, RSA.DigestAlgorithm.sha1), (.sha256, .sha256), (.sha512, .sha1)])
    func wrongOAEP(hash: RSA.DigestAlgorithm, maskHash: RSA.DigestAlgorithm) throws {
        let key = try OAEPVectors.key.get(), label: [UInt8] = [9, 8, 7]
        let padding = RSA.EncryptionPadding.oaep(hash: hash, maskHash: maskHash, label: label)
        let message = Self.message(20), hashCount = hash.digestByteCount
        let padded = 256 - 1 - 2 * hashCount - message.count - 1
        let right = rsaDigest(label, hash) + [UInt8](repeating: 0, count: padded) + [1] + message
        func decrypt(_ data: [UInt8], first: UInt8 = 0) throws -> [UInt8] {
            let block = Self.oaepBlock(data, first: first, hash, maskHash)
            return try key.decrypted(key.publicKey.raised(block), padding)
        }
        #expect(try decrypt(right) == message)
        #expect(throws: BytesError.mismatch, "the first byte") { _ = try decrypt(right, first: 1) }
        // Any byte of the label's hash, any bit of the last; any byte of the padding, by another than 1, which would end it; the 1.
        for index in Array(0..<hashCount) + [hashCount, hashCount + 1, hashCount + padded / 2, hashCount + padded - 1, hashCount + padded] {
            for change in index == hashCount - 1 ? (0..<8).map({ UInt8(1) << $0 }) : [0x82] {
                var wrong = right
                wrong[index] ^= change
                #expect(throws: BytesError.mismatch, "byte \(index)") { _ = try decrypt(wrong) }
            }
        }
        // No 1 at all, or only as the last byte: an empty message.
        let hashed = rsaDigest(label, hash), rest = right.count - hashCount
        #expect(throws: BytesError.mismatch) { _ = try decrypt(hashed + [UInt8](repeating: 0, count: rest)) }
        #expect(try decrypt(hashed + [UInt8](repeating: 0, count: rest - 1) + [1]) == [])
        #expect(throws: BytesError.mismatch) { _ = try decrypt([UInt8](repeating: 0, count: right.count)) }
        #expect(throws: BytesError.mismatch) { _ = try decrypt([UInt8](repeating: 0xFF, count: right.count)) }
        // The 1 first: the longest message.
        #expect(try decrypt(hashed + [1] + [UInt8](repeating: 5, count: rest - 1)) == [UInt8](repeating: 5, count: rest - 1))
        // The right padding, and another label, hash, mask, or scheme.
        let ciphertext = try key.publicKey.encrypted(message, padding)
        for other in [
            .oaep(hash: hash, maskHash: maskHash), .oaep(hash: hash, maskHash: maskHash, label: label + [0]), .oaep(hash: .sha384, maskHash: maskHash, label: label),
            .oaep(hash: hash, maskHash: .sha384, label: label),
        ] as [RSA.EncryptionPadding] {
            #expect(throws: BytesError.mismatch, "\(other)") { _ = try key.decrypted(ciphertext, other) }
        }
        #expect(try key.decrypted(ciphertext, .pkcs1v15) != message)
    }

    /// PKCS #1 v1.5's block: 0, 2, the padding, a 0, and the message.
    static func pkcs1Block(byteCount k: Int, messageByteCount: Int) -> [UInt8] {
        [0, 2] + (0..<(k - 3 - messageByteCount)).map { UInt8($0 % 255) + 1 } + [0] + message(messageByteCount)
    }

    static func wrongPKCS1Blocks(byteCount k: Int) -> [(String, [UInt8])] {
        let right = pkcs1Block(byteCount: k, messageByteCount: 20)
        func changed(_ index: Int, _ value: UInt8) -> [UInt8] {
            var block = right
            block[index] = value
            return block
        }
        var blocks = [("first byte 1", changed(0, 1)), ("type 0", changed(1, 0)), ("type 1", changed(1, 1)), ("type 3", changed(1, 3))]
        blocks += (2..<10).map { ("0 at \($0)", changed($0, 0)) }
        blocks.append(("no 0", right.enumerated().map { $0.offset > 1 && $0.element == 0 ? 7 : $0.element }))
        blocks.append(("all 0", [UInt8](repeating: 0, count: k)))
        blocks.append(("1", [UInt8](repeating: 0, count: k - 1) + [1]))
        return blocks
    }

    /// No error, and nothing of what the block holds: a message of the key's and the ciphertext's making.
    @Test func wrongPKCS1() throws {
        let key = try OAEPVectors.key.get()
        func decrypt(_ block: [UInt8]) throws -> [UInt8] {
            try key.decrypted(key.publicKey.raised(block), .pkcs1v15)
        }
        for count in [0, 1, 20, 244, 245] {
            #expect(try decrypt(Self.pkcs1Block(byteCount: 256, messageByteCount: count)) == Self.message(count))
        }
        var lengths = Set<Int>()
        for (name, block) in Self.wrongPKCS1Blocks(byteCount: 256) {
            let message = try decrypt(block)
            #expect(try decrypt(block) == message, "\(name)")
            #expect(message.count <= 245 && (message.count < 4 || !block.suffix(message.count).elementsEqual(message)), "\(name)")
            lengths.insert(message.count)
        }
        #expect(lengths.count > 8)
    }

    // MARK: Wrong ciphertexts and keys

    @Test(arguments: [RSA.EncryptionPadding.oaep(hash: .sha1), .pkcs1v15]) func wrongCiphertexts(padding: RSA.EncryptionPadding) throws {
        let key = try OAEPVectors.key.get(), k = key.publicKey.modulusByteCount
        let ciphertext = try key.publicKey.encrypted(Self.message(20), padding)
        for wrong in [[], [0], Array(ciphertext.dropLast()), Array(ciphertext.dropFirst()), ciphertext + [0], [0] + ciphertext, [UInt8](repeating: 0, count: 512)] {
            #expect(throws: BytesError.invalidValue, "\(wrong.count) bytes") { _ = try key.decrypted(wrong, padding) }
        }
        // n, n + 1, and the largest number of as many bytes; n − 1 is one, padded wrong.
        let modulus = key.publicKey.modulusBytes
        var next = modulus, previous = modulus
        next[k - 1] += 1
        previous[k - 1] -= 1
        for wrong in [modulus, next, [UInt8](repeating: 0xFF, count: k)] {
            #expect(throws: BytesError.invalidValue) { _ = try key.decrypted(wrong, padding) }
        }
        var flipped = ciphertext
        flipped[k - 1] ^= 1
        for wrong in [previous, flipped, [UInt8](repeating: 0, count: k)] {
            switch padding {
            case .oaep: #expect(throws: BytesError.mismatch) { _ = try key.decrypted(wrong, padding) }
            case .pkcs1v15: #expect(try key.decrypted(wrong, padding) != Self.message(20))
            }
        }
    }

    @Test func wrongKey() throws {
        let key = try OAEPVectors.key.get()
        let other = try RSASigningTests.privateKey(hex(OAEPVectors.file("rsa_oaep_2048_sha256_mgf1sha256_test.json").testGroups[0].privateKeyPkcs8))
        try #require(other.publicKey != key.publicKey)
        // (Below both moduli: another ciphertext if it isn't.)
        var ciphertext: [UInt8]
        repeat {
            ciphertext = try key.publicKey.encrypted(Self.message(20), .oaep(hash: .sha1))
        } while !ciphertext.lexicographicallyPrecedes(other.publicKey.modulusBytes)
        #expect(throws: BytesError.mismatch) { _ = try other.decrypted(ciphertext, .oaep(hash: .sha1)) }
    }

    /// A key whose dp is wrong decrypts nothing: the check against the public key.
    @Test func faultCaught() throws {
        let der = try hex(OAEPVectors.file("rsa_oaep_2048_sha1_mgf1sha1_test.json").testGroups[0].privateKeyPkcs8)
        // PKCS #8's header is 26 bytes, before PKCS #1's sequence.
        var values = RSASigningTests.integers(Array(der.dropFirst(26)))
        values[6][values[6].count - 1] ^= 2
        let broken = RSASigningTests.element(0x30, values.flatMap { RSASigningTests.integer($0) })
        let key = try RSASigningTests.privateKey(broken)
        for padding in [RSA.EncryptionPadding.oaep(hash: .sha1), .pkcs1v15] {
            let ciphertext = try key.publicKey.encrypted(Self.message(5), padding)
            #expect(throws: BytesError.invalidValue) { _ = try key.decrypted(ciphertext, padding) }
        }
    }

    /// The arithmetic in constant time against verification's, at every size it has and at both ends of the range.
    @Test(.enabled(if: opensslPath != nil), arguments: [1024, 1100, 1536, 2056, 3000, 4090]) func smallestAndLargest(bits: Int) throws {
        let openssl = try OpenSSLKey(bits: bits)
        defer { openssl.directory.remove() }
        // (A message of zeros, padded with the least: PKCS #1 v1.5's block is all but known, and OpenSSL reads it.)
        let maximum = openssl.publicKey.maximumByteCount(.pkcs1v15)
        for message in [[UInt8](repeating: 0, count: maximum), [UInt8](repeating: 0xFF, count: maximum)] {
            #expect(try openssl.decrypt(openssl.publicKey.encrypted(message, .pkcs1v15), .pkcs1v15) == message)
        }
    }
}

@Suite(.bulk) struct RSAEncryptionBulkTests {
    @Test func wycheproofHashes() throws {
        let counts = try RSAEncryptionTests.check("rsa_oaep_misc_test.json")
        #expect(counts.decrypted > 400, "\(counts)")
    }

    @Test(arguments: RSAEncryptionTests.paddings) func everyLength(padding: RSA.EncryptionPadding) throws {
        let key = try OAEPVectors.key.get()
        try RSAEncryptionTests.checkLengths(key, padding, 0...key.publicKey.maximumByteCount(padding))
    }
}
