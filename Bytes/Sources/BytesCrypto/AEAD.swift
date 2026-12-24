package import Bytes

/// Authenticated encryption with associated data (RFC 5116) as ``AESGCM`` and ``ChaCha20Poly1305`` both do it: in
/// place, a 12-byte nonce, a 16-byte tag. The TLS record layer, HPKE, and the tests treat the two alike through it.
package protocol AEAD: Sendable {
    /// The longest message one call takes.
    static var maximumMessageByteCount: Int { get }

    /// Creates the cipher with `key` (a size the cipher takes; a precondition otherwise).
    init(key: RawSpan)

    /// Encrypts `message` in place and returns the tag authenticating it and `aad`.
    func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8>

    /// Checks `tag` against `message` (ciphertext) and `aad`, then decrypts `message` in place; a forged message is
    /// left as it was.
    func open(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan) throws(BytesError)
}

package extension AEAD {
    /// A nonce's size.
    static var nonceByteCount: Int { 12 }
    /// A tag's size.
    static var tagByteCount: Int { 16 }
}

package extension AEAD {
    /// Encrypts `message`, whose first bytes are taken from `content` (the rest is there already), and returns its tag.
    /// (``AESGCM`` has its own, which reads and writes them once.)
    func seal(copying content: RawSpan, to message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        message.copyBytes(from: content, toByteOffset: 0)
        return seal(&message, nonce: nonce, authenticating: aad)
    }

    /// Checks `tag` against `ciphertext` and `aad`, then decrypts into `message`, as long as `ciphertext`. When it throws,
    /// `message` holds nothing of the plaintext.
    func open(
        copying ciphertext: RawSpan, to message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan
    ) throws(BytesError) {
        message.copyBytes(from: ciphertext, toByteOffset: 0)
        try open(&message, nonce: nonce, authenticating: aad, tag: tag)
    }
}

extension AESGCM: AEAD {}
extension ChaCha20Poly1305: AEAD {}

/// One of the AEADs, keyed, chosen at run time: a TLS suite's, an HPKE context's.
///
/// Two optionals (exactly one set) and `mutating` methods, not an enum: a non-mutating call on a payload of an enum
/// held in mutable storage (a TLS record protection's, an HPKE context's) copied the whole 560-byte enum out of the
/// storage, then the payload into another copy, and the call took a third (`memcpy` of 0x230 three times a record).
/// Optional chaining from `inout self` projects the payload in place; one copy is left, the one any large value takes
/// from mutable memory into a non-mutating call (`AESGCM.seal`'s own; ChaCha20-Poly1305's key is 32 bytes).
struct KeyedAEAD: Sendable {
    private var aesGCMCipher: AESGCM?
    private var chaCha20Poly1305Cipher: ChaCha20Poly1305?

    /// AES-GCM.
    static func aesGCM(_ aead: AESGCM) -> KeyedAEAD {
        KeyedAEAD(aesGCMCipher: aead, chaCha20Poly1305Cipher: nil)
    }

    /// ChaCha20-Poly1305.
    static func chaCha20Poly1305(_ aead: ChaCha20Poly1305) -> KeyedAEAD {
        KeyedAEAD(aesGCMCipher: nil, chaCha20Poly1305Cipher: aead)
    }

    /// `mutating` only so that the cipher is reached in place (see above); nothing changes.
    @inline(__always)
    mutating func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        if let tag = aesGCMCipher?.seal(&message, nonce: nonce, authenticating: aad) { return tag }
        // Exactly one is set: the constructors above are the only ones. (A third cipher needs a branch here and in
        // `open`, or it traps on this unwrap: the exhaustive switches over suites and HPKE's AEADs name it, not this.)
        return chaCha20Poly1305Cipher!.seal(&message, nonce: nonce, authenticating: aad)
    }

    /// `mutating` only so that the cipher is reached in place (see above); nothing changes.
    @inline(__always)
    mutating func open(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan) throws(BytesError) {
        if aesGCMCipher != nil {
            try aesGCMCipher?.open(&message, nonce: nonce, authenticating: aad, tag: tag)
        } else {
            try chaCha20Poly1305Cipher!.open(&message, nonce: nonce, authenticating: aad, tag: tag)
        }
    }

    /// `mutating` as above.
    @inline(__always)
    mutating func seal(
        copying content: RawSpan, to message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan
    ) -> InlineArray<16, UInt8> {
        if let tag = aesGCMCipher?.seal(copying: content, to: &message, nonce: nonce, authenticating: aad) { return tag }
        return chaCha20Poly1305Cipher!.seal(copying: content, to: &message, nonce: nonce, authenticating: aad)
    }

    /// `mutating` as above.
    @inline(__always)
    mutating func open(
        copying ciphertext: RawSpan, to message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan
    ) throws(BytesError) {
        if aesGCMCipher != nil {
            try aesGCMCipher?.open(copying: ciphertext, to: &message, nonce: nonce, authenticating: aad, tag: tag)
        } else {
            try chaCha20Poly1305Cipher!.open(copying: ciphertext, to: &message, nonce: nonce, authenticating: aad, tag: tag)
        }
    }
}

/// The nonce of message `sequence` under TLS 1.3 (RFC 8446, 5.3) and HPKE (RFC 9180, 5.2): `base` XOR the sequence
/// number, big-endian in its last 8 bytes.
@inline(__always)
func perMessageNonce(_ base: InlineArray<12, UInt8>, sequence: UInt64) -> InlineArray<12, UInt8> {
    var nonce = base
    for index in 0..<8 {
        nonce[4 &+ index] ^= UInt8(truncatingIfNeeded: sequence &>> UInt64(56 &- 8 &* index))
    }
    return nonce
}
