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

extension AESGCM: AEAD {}
extension ChaCha20Poly1305: AEAD {}

/// One of the AEADs, keyed, chosen at run time: a TLS suite's, an HPKE context's.
enum KeyedAEAD: Sendable {
    case aesGCM(AESGCM)
    case chaCha20Poly1305(ChaCha20Poly1305)

    @inline(__always)
    func seal(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan) -> InlineArray<16, UInt8> {
        switch self {
        case let .aesGCM(aead): aead.seal(&message, nonce: nonce, authenticating: aad)
        case let .chaCha20Poly1305(aead): aead.seal(&message, nonce: nonce, authenticating: aad)
        }
    }

    @inline(__always)
    func open(_ message: inout MutableRawSpan, nonce: RawSpan, authenticating aad: RawSpan, tag: RawSpan) throws(BytesError) {
        switch self {
        case let .aesGCM(aead): try aead.open(&message, nonce: nonce, authenticating: aad, tag: tag)
        case let .chaCha20Poly1305(aead): try aead.open(&message, nonce: nonce, authenticating: aad, tag: tag)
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
