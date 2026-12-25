import Bytes
import BytesCrypto
import Synchronization
import Testing

/// That keys are cleared when they're of no use any more, where the memory is the test's to look at.
@Suite struct KeyClearingTests {
    private static let secret = (0..<66).map { UInt8(truncatingIfNeeded: $0 &* 37 | 1) }

    private static func secret(_ count: Int) -> [UInt8] { Array(secret.suffix(count)) }

    /// Wipes `value` where it is: something was there, and then only zeros.
    private static func expectCleared<Value>(_ value: Value, _ wipe: (inout Value) -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
        var value = value
        let before = withUnsafeBytes(of: &value) { bytes in bytes.count { $0 != 0 } }
        #expect(before >= 16, sourceLocation: sourceLocation)
        wipe(&value)
        let after = withUnsafeBytes(of: &value) { bytes in bytes.count { $0 != 0 } }
        #expect(after == 0, sourceLocation: sourceLocation)
    }

    @Test func privateKeysWipe() throws {
        try Self.expectCleared(P256.PrivateKey(rawRepresentation: Self.secret(32).span.bytes)) { $0.wipe() }
        try Self.expectCleared(P384.PrivateKey(rawRepresentation: Self.secret(48).span.bytes)) { $0.wipe() }
        // (Below the order: P-521's has 521 bits of 528.)
        try Self.expectCleared(P521.PrivateKey(rawRepresentation: ([0, 0] + Self.secret(64)).span.bytes)) { $0.wipe() }
        try Self.expectCleared(X25519.PrivateKey(rawRepresentation: Self.secret(32).span.bytes)) { $0.wipe() }
    }

    @Test func ciphersAndHashesWipe() {
        let key = Self.secret(32)
        Self.expectCleared(AES(key: key.span.bytes)) { $0.wipe() }
        Self.expectCleared(AES.CBCDecryptor(key: key.span.bytes, iv: Self.secret(16).span.bytes)) { $0.wipe() }
        Self.expectCleared(AESGCM(key: key.span.bytes)) { $0.wipe() }
        Self.expectCleared(ChaCha20Poly1305(key: key.span.bytes)) { $0.wipe() }
        Self.expectCleared(BLAKE2s(key: key.span.bytes)) { $0.wipe() }
        Self.expectCleared(BLAKE2sp(key: key.span.bytes)) { $0.wipe() }
        for algorithm in [HashAlgorithm.sha1, .sha256, .sha384, .sha512] {
            var hasher = HashAlgorithm.Hasher(algorithm)
            hasher.update(key.span.bytes)
            Self.expectCleared(hasher) { $0.wipe() }
        }
        var cipher = TripleDES(key: Self.secret(24).span.bytes)
        let ciphertext: UInt64 = 0x0123_4567_89AB_CDEF
        #expect(cipher.decrypt(ciphertext) != ciphertext)
        cipher.clear()
        #expect(cipher.rounds.allSatisfy { $0 == 0 })
    }

    /// The memory stays the test's: the key schedule and the secrets go with the sender and the recipient, or with `wipe()`.
    @Test(arguments: [false, true]) func hpkeContextsAreCleared(isWiped: Bool) throws {
        typealias Context = HPKE.Context
        let key = try P256.PrivateKey(rawRepresentation: Self.secret(32).span.bytes)
        let senders = UnsafeMutablePointer<HPKE.Sender>.allocate(capacity: 1), recipients = UnsafeMutablePointer<HPKE.Recipient>.allocate(capacity: 1)
        defer {
            senders.deallocate()
            recipients.deallocate()
        }
        senders.initialize(to: HPKE.Sender(recipientKey: key.publicKey, aead: .aes256GCM, info: RawSpan()))
        try recipients.initialize(to: HPKE.Recipient(
            privateKey: key, aead: .aes256GCM, info: RawSpan(), encapsulatedKey: senders.pointee.encapsulatedKey.span.bytes
        ))
        let contexts = [
            withUnsafePointer(to: &senders.pointee.context.value) { UnsafeRawPointer($0) },
            withUnsafePointer(to: &recipients.pointee.context.value) { UnsafeRawPointer($0) },
        ]
        func bytesSet(_ context: UnsafeRawPointer) -> Int {
            UnsafeRawBufferPointer(start: context, count: MemoryLayout<Context>.size).count { $0 != 0 }
        }
        #expect(contexts.allSatisfy { bytesSet($0) > 256 })
        if isWiped {
            senders.pointee.wipe()
            recipients.pointee.wipe()
            // (An optional's `nil` may be a byte that's set.)
            #expect(contexts.allSatisfy { bytesSet($0) <= 1 })
        }
        senders.deinitialize(count: 1)
        recipients.deinitialize(count: 1)
        #expect(contexts.allSatisfy { bytesSet($0) <= 1 })
    }

    /// Keys that are values, in the cache's own memory, which grows past its first room: each wiped, once, and still its own when it is.
    @Test func cachedValuesAreWipedOnce() {
        typealias Key = InlineArray<32, UInt8>
        final class Wiped: Sendable {
            let ids = Mutex<[UInt8]>([])
        }
        let wiped = Wiped()
        do {
            let cache = KeyDerivationCache<Int, Key>(capacity: 20) { key in
                let id = key[0]
                #expect(key.span.indices.allSatisfy { key[$0] == id })
                wiped.ids.withLock { $0.append(id) }
                secureZero(&key)
            }
            for id in 1...30 {
                #expect(cache.keys(for: id) { Key(repeating: UInt8(id)) }[31] == UInt8(id))
            }
            // The oldest ten went for room, and the others are kept.
            #expect(wiped.ids.withLock { $0 } == Array(1...10))
            for id in 11...30 {
                #expect(cache.keys(for: id) { Key(repeating: 0) }[31] == UInt8(id))
            }
        }
        #expect(wiped.ids.withLock { $0.sorted() } == Array(1...30))
    }

    /// Copies of an RSA or Ed25519 key share their secrets, which stay for the last of them.
    @Test func sharedSecretsStayForTheLastCopy() throws {
        let message = Array("message".utf8)
        var first: Ed25519.PrivateKey? = try Ed25519.PrivateKey(rawRepresentation: Self.secret(32).span.bytes)
        let expected = first!.signature(for: message.span.bytes)
        let second = first!
        first = nil
        #expect(second.signature(for: message.span.bytes) == expected)
        #expect(second.rawRepresentation == Self.secret(32))
    }

    /// Of several documents the first with the label is given, and any that's malformed is an error, whichever it is.
    @Test func otherDocumentsDontChangeTheAnswer() throws {
        let key = try P256.PrivateKey(rawRepresentation: Self.secret(32).span.bytes), other = P256.PrivateKey()
        let text = key.pemRepresentation, otherText = other.pemRepresentation
        #expect(try PEM.decode(text + "\n" + otherText, label: "EC PRIVATE KEY") == key.derRepresentation)
        #expect(try P256.PrivateKey(pemRepresentation: text + "\n" + otherText).rawRepresentation == key.rawRepresentation)
        var broken = Array(otherText.utf8)
        broken[broken.count - 40] = 0x21
        #expect(throws: BytesError.invalidValue) { _ = try PEM.decode(text + "\n" + String(decoding: broken, as: UTF8.self), label: "EC PRIVATE KEY") }
    }
}
