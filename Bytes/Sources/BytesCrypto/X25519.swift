public import Bytes

// X25519 (RFC 7748): Diffie–Hellman on Curve25519's u coordinates, by the Montgomery ladder. A public key is Ed25519's
// base point multiplied (Ed25519.swift), 2.7 times as fast.
//
// The ladder's steps are `ladderInLanes`'s (X25519Lanes.swift) in builds with the vector instructions, and `ladder`'s, here, in the others.
//
// Constant time in the private key: 255 equal steps, a bit's effect a mask that chooses which point is doubled, field
// arithmetic without branches (Curve25519Field.swift), and a constant-time safegcd inversion (fixed rounds; SafeGCD.swift). `Tools/ct-check` counts the
// same instructions for every key (Bytes/ct-gates.tsv).

/// X25519 (RFC 7748): the key agreement TLS 1.3, HPKE, and SSH use most.
///
/// ```swift
/// let privateKey = X25519.PrivateKey()
/// send(privateKey.publicKey.rawBytes)                                     // 32 bytes
/// let peer = try X25519.PublicKey(rawRepresentation: received)
/// let secret = try privateKey.sharedSecret(with: peer)                    // InlineArray<32, UInt8>
/// ```
///
/// Everything here allocates nothing except the array forms, and is constant-time in the private key.
public enum X25519 {
    /// A public key: a u coordinate, 32 bytes. Any 32 bytes are one (RFC 7748, 5): what's wrong with a key shows in
    /// ``PrivateKey/sharedSecret(with:)``.
    public struct PublicKey: Sendable, BitwiseCopyable, Equatable {
        /// The bytes as four little-endian words, as received: the top bit, and values of p or more, kept.
        let words: InlineArray<4, UInt64>

        init(words: InlineArray<4, UInt64>) {
            self.words = words
        }

        /// A key from its 32 bytes, little-endian (RFC 7748's encoding, and CryptoKit's `rawRepresentation`).
        ///
        /// - Parameter rawRepresentation: 32 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 32 else { throw .invalidValue }
            words = X25519.words(rawRepresentation)
        }

        /// The key's 32 bytes, as they were given.
        public var rawRepresentation: [UInt8] {
            let bytes = rawBytes
            return [UInt8](copying: bytes.span.bytes)
        }

        /// ``rawRepresentation`` without allocating.
        public var rawBytes: InlineArray<32, UInt8> { X25519.bytes(words) }

        /// Whether two keys are the same bytes (public values: not constant-time).
        public static func ==(a: Self, b: Self) -> Bool {
            (a.words[0] ^ b.words[0]) | (a.words[1] ^ b.words[1]) | (a.words[2] ^ b.words[2]) | (a.words[3] ^ b.words[3]) == 0
        }
    }

    /// A private key: 32 random bytes, with its public key.
    public struct PrivateKey: Sendable, BitwiseCopyable {
        /// The bytes as four little-endian words, as given: RFC 7748's clamping is the ladder's.
        let words: InlineArray<4, UInt64>
        /// The public key.
        public let publicKey: PublicKey

        /// Clears the key (and the public key with it) with a store the optimizer keeps: once it's of no use any more. It can't be used afterwards; copies
        /// of it aren't reached, so don't make any. (The key is in the value itself, so that one made for a handshake allocates nothing. What an operation
        /// with it leaves on the stack is cleared by the operation.)
        public mutating func wipe() { secureZero(&self) }

        /// A random key from the system's secure generator.
        public init() {
            self = erasingDeadStack {
                var generator = SystemRandomNumberGenerator()
                var bytes = InlineArray<32, UInt8>(repeating: 0)
                randomFill(&bytes, count: 32, using: &generator)
                return Self(words: X25519.words(bytes.span.bytes))
            }
        }

        /// A key from its 32 bytes (CryptoKit's `rawRepresentation`). Any 32 bytes are a key: RFC 7748 fixes five of
        /// the bits when it's used.
        ///
        /// - Parameter rawRepresentation: 32 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 32 else { throw .invalidValue }
            self = erasingDeadStack { Self(words: X25519.words(rawRepresentation)) }
        }

        init(words: InlineArray<4, UInt64>) {
            self.words = words
            publicKey = PublicKey(words: withDataIndependentTiming { X25519.multiplyBase(by: words) })
        }

        /// The key's 32 bytes, as they were given: the caller's to clear (``secureZero(_:)-([UInt8])``).
        public var rawRepresentation: [UInt8] { withRawRepresentation { [UInt8](copying: $0) } }

        /// Calls `body` with ``rawRepresentation``'s bytes in a buffer cleared afterwards: the key without a copy in an
        /// array that outlives its use. Keep it in ``SecretBytes`` to hold it for long.
        ///
        /// - Parameter body: What reads the key (32 bytes); the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            var bytes = X25519.bytes(words)
            var raw = bytes.mutableBytes
            defer { secureZero(&raw) }
            return try body(raw.bytes)
        }

        /// X25519 (RFC 7748, 6.1): the secret shared with the owner of `publicKey`. Constant-time in the private key.
        /// Allocates nothing.
        ///
        /// - Parameter publicKey: The other party's key.
        /// - Returns: The shared secret: 32 bytes, the caller's to clear. Derive keys from it (HKDF); don't use it as one.
        /// - Throws: ``BytesError/invalidValue`` if the secret is all zeros: the peer's key is a point of small order,
        ///   which gives the same secret whatever the private key (RFC 7748, 6.1; RFC 8446, 7.4.2 requires the check).
        public func sharedSecret(with publicKey: PublicKey) throws(BytesError) -> InlineArray<32, UInt8> {
            try erasingDeadStack { () throws(BytesError) in
                let secret = withDataIndependentTiming { X25519.multiply(publicKey.words, by: words) }
                guard zeroMask(secret[0] | secret[1] | secret[2] | secret[3]) == 0 else { throw .invalidValue }
                return X25519.bytes(secret)
            }
        }
    }

    /// 32 bytes as four little-endian words.
    @inline(__always)
    static func words(_ bytes: RawSpan) -> InlineArray<4, UInt64> {
        [UInt64(littleEndian: bytes.load(fromByteOffset: 0, as: UInt64.self)), UInt64(littleEndian: bytes.load(fromByteOffset: 8, as: UInt64.self)),
         UInt64(littleEndian: bytes.load(fromByteOffset: 16, as: UInt64.self)), UInt64(littleEndian: bytes.load(fromByteOffset: 24, as: UInt64.self))]
    }

    /// Four words as 32 little-endian bytes.
    @inline(__always)
    static func bytes(_ words: InlineArray<4, UInt64>) -> InlineArray<32, UInt8> {
        inlineBytes { output in
            for index in 0..<4 {
                output.storeBytes(of: words[index].littleEndian, toByteOffset: 8 &* index, as: UInt64.self)
            }
        }
    }

    /// X25519(scalar, u): the scalar clamped, u's top bit ignored.
    @inline(never)
    static func multiply(_ u: InlineArray<4, UInt64>, by scalar: InlineArray<4, UInt64>) -> InlineArray<4, UInt64> {
        var u = u
        u[3] &= .max &>> 1
        #if HardwareCrypto && arch(arm64) && !Portable
        let (x, z) = ladderInLanes(scalar, Curve25519Field(words: u))
        #else
        let (x, z) = ladder(scalar, Curve25519Field(words: u))
        #endif
        return (x * z.inverted).canonicalWords
    }

    /// X25519(scalar, 9): a public key. The point with u = 9 is Ed25519's base point on the other form of the curve (RFC 7748,
    /// 4.1: u = (1 + y)/(1 − y)), whose multiples are in a table.
    ///
    /// The scalar is taken mod L, the base point's order: clamped, it has more bits than the comb has digits for.
    static func multiplyBase(by scalar: InlineArray<4, UInt64>) -> InlineArray<4, UInt64> {
        let point = Ed25519.multiplyBase(by: Ed25519.Scalar(reducing: clamped(scalar)).canonicalWords)
        return ((point.z + point.y) * (point.z - point.y).inverted).canonicalWords
    }

    /// RFC 7748's five fixed bits (section 5): a multiple of 8, of 255 bits.
    @inline(__always)
    static func clamped(_ scalar: InlineArray<4, UInt64>) -> InlineArray<4, UInt64> {
        var k = scalar
        k[0] &= ~7
        k[3] = k[3] & (.max &>> 1) | 1 &<< 62
        return k
    }

    /// ``multiply(_:by:)`` as it is, and with the ladder of the general registers, which is all there is without the vector instructions: for the tests.
    package static func multiplyAsBuilt(_ u: InlineArray<4, UInt64>, by scalar: InlineArray<4, UInt64>) -> InlineArray<4, UInt64> { multiply(u, by: scalar) }

    @inline(never)
    package static func multiplyInWords(_ u: InlineArray<4, UInt64>, by scalar: InlineArray<4, UInt64>) -> InlineArray<4, UInt64> {
        var u = u
        u[3] &= .max &>> 1
        let (x, z) = ladder(scalar, Curve25519Field(words: u))
        return (x * z.inverted).canonicalWords
    }

    /// RFC 7748's ladder (section 5) from u: the result's two coordinates.
    ///
    /// The two points aren't swapped: a step's sum, (x₂ + z₂)(x₃ − z₃) ± (x₂ − z₂)(x₃ + z₃), only changes sign when they
    /// are, before it's squared, so the bit just chooses which point is doubled (3% fewer cycles than swapping).
    /// After a step x₂:z₂ is the doubled one and x₃:z₃ the sum, so which of the scalar's two multiples x₂:z₂ holds is that
    /// step's bit; the last bits are 0 (the clamping), so it ends with the scalar's own.
    @inline(__always)
    static func ladder(_ scalar: InlineArray<4, UInt64>, _ u: Curve25519Field) -> (x: Curve25519Field, z: Curve25519Field) {
        let k = clamped(scalar)
        var x2 = Curve25519Field.one, z2 = Curve25519Field.zero, x3 = u, z3 = Curve25519Field.one
        var previous: UInt64 = 0
        for index in (0..<255).reversed() {
            let bit = (k[index &>> 6] &>> UInt64(index & 63)) & 1
            let other = 0 &- (previous ^ bit)
            previous = bit
            let a = x2 + z2, b = x2 - z2, c = x3 + z3, d = x3 - z3
            let da = d * a, cb = c * b
            let aa = Curve25519Field.select(a, c, mask: other).squared
            let bb = Curve25519Field.select(b, d, mask: other).squared
            let e = aa - bb
            x3 = (da + cb).squared
            z3 = u * (da - cb).squared
            x2 = aa * bb
            z2 = e * aa.adding(e, times: 121_665)
        }
        return (x2, z2)
    }
}
