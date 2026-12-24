internal import Bytes

// Keys and ECDSA signatures, generic over the curve: parsing (X9.63, SEC 1, PKCS #8, SubjectPublicKeyInfo, PEM),
// ECDSA verification (SEC 1, 4.1.4), and ECDH (SEC 1, 3.3.1). `P256` and `P384` wrap these in concrete types.
//
// What runs in constant time: everything that touches a private key: deriving its public key (and signing's k·G),
// by the generator's comb (`JacobianPoint.multiplyGenerator`: signed 7-bit digits, every table entry read under a
// `cmeq` mask, the mixed addition's special cases chosen by masks) where the curve has one (P-256), else by
// `JacobianPoint.multiply`; and ECDH, by `multiply` (signed 5-bit windows, masked reads of all 16 entries, the
// special cases by masks); then affine coordinates by a constant-time inversion (P-256: safegcd, SafeGCD.swift; P-384: Fermat's). Checked in
// the compiled code (Xcode 27.3, 2026-11-28, default and no-C builds): `combMultiply` branches only on its window
// counter and position, `combSelect` is `cmeq`/`and`/`orr` over a fixed 64 entries, `multiply`'s table read is
// `cmp`/`csel`/`bit` over all 16 entries, `doubled`, `addingReportingDoubling`, and `addingAffine` branch only on the
// stack guard, and the inversions only on loop counters or public exponents (safegcd: fixed rounds, a `nobranch` row in codegen-gates.tsv); `Tools/ct-check` counts are the same
// for every secret (public key, signing per nonce and per key, ECDH, both curves). Parsing a private key checks its range
// with ordinary comparisons, and comparing an embedded public key with the derived one isn't constant-time
// either: both only say whether a key is well formed. Verification handles nothing secret and isn't constant-time.

/// Reads an AlgorithmIdentifier for an EC key on `curve`: SEQUENCE { id-ecPublicKey, namedCurve }. Explicit curve
/// parameters (RFC 5480 forbids them) are rejected.
func readECAlgorithm(_ reader: inout AlignedBytesReader, curve: ASN1ObjectIdentifier) throws(BytesError) {
    try reader.readASN1(.sequence) { algorithm throws(BytesError) in
        guard try ASN1ObjectIdentifier.ecPublicKey.matches(algorithm.readASN1Contents(.objectIdentifier)),
              try curve.matches(algorithm.readASN1Contents(.objectIdentifier))
        else { throw .invalidValue }
    }
}

/// `magnitude` (big-endian, no more than `count` bytes once leading zeros are dropped) left-padded with zeros to
/// `count` bytes in `output`.
///
/// - Throws: ``BytesError/invalidValue`` if the value doesn't fit.
func leftPad(_ magnitude: RawSpan, to count: Int, into output: inout MutableRawSpan) throws(BytesError) {
    var start = 0
    while start < magnitude.byteCount, magnitude.byte(at: start) == 0 {
        start &+= 1
    }
    let significant = magnitude.byteCount &- start
    guard significant <= count else { throw .invalidValue }
    for index in 0..<(count &- significant) {
        output.storeBytes(of: 0, toByteOffset: index, as: UInt8.self)
    }
    output.copyBytes(from: magnitude.extracting(droppingFirst: start), toByteOffset: count &- significant)
}

/// `count` bytes filled by `write`: the fixed-size forms of keys and signatures.
@inline(__always)
func inlineBytes<let count: Int>(_ write: (inout MutableRawSpan) -> Void) -> InlineArray<count, UInt8> {
    var bytes = InlineArray<count, UInt8>(repeating: 0)
    var span = bytes.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    write(&raw)
    return bytes
}

/// The first `count` bytes of `bytes` (a multiple of 8) from `generator`, a 64-bit draw for every 8 bytes.
@inline(__always)
package func randomFill<let size: Int, G: RandomNumberGenerator>(
    _ bytes: inout InlineArray<size, UInt8>, count: Int, using generator: inout G
) {
    precondition(count % 8 == 0 && count <= size)
    var span = bytes.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    for offset in stride(from: 0, to: count, by: 8) {
        raw.storeBytes(of: generator.next().littleEndian, toByteOffset: offset, as: UInt64.self)
    }
}

// MARK: - Public keys

struct ECPublicKeyCore<C: PrimeCurve>: Sendable, BitwiseCopyable {
    let point: AffinePoint<C>

    init(point: AffinePoint<C>) {
        self.point = point
    }

    /// SubjectPublicKeyInfo (RFC 5480): SEQUENCE { AlgorithmIdentifier, BIT STRING (the X9.63 point) }.
    init(subjectPublicKeyInfo der: RawSpan) throws(BytesError) {
        point = try parseDER(der, .sequence) { info throws(BytesError) in
            try readECAlgorithm(&info, curve: C.objectIdentifier)
            return try AffinePoint(x963: info.readASN1BitString())
        }
    }

    init(pem: String) throws(BytesError) {
        let der = try PEM.decode(pem, label: "PUBLIC KEY")
        try self.init(subjectPublicKeyInfo: der.span.bytes)
    }

    /// The uncompressed X9.63 form.
    var x963: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 1 &+ 2 &* C.byteCount)
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        point.writeX963(to: &raw)
        return bytes
    }

    /// SubjectPublicKeyInfo DER, the point uncompressed (as OpenSSL and CryptoKit write it).
    var subjectPublicKeyInfo: [UInt8] {
        let point = x963
        // Two identifiers and the bit string's header, then the point; reserved lengths for the two sequences.
        let bound = point.count &+ 1 &+ 2 &* ASN1ObjectIdentifier.maximumByteCount &+ 5 &* DERWriter.headerBound
        return DERWriter.encode(maximumByteCount: bound) { writer throws(BytesError) in
            try writer.writeASN1(.sequence) { info throws(BytesError) in
                try info.writeASN1(.sequence) { algorithm throws(BytesError) in
                    try algorithm.writeASN1(.ecPublicKey)
                    try algorithm.writeASN1(C.objectIdentifier)
                }
                try info.writeASN1BitString(point.span.bytes)
            }
        }
    }

    /// Whether `other` is the same point (public values: not constant-time).
    func isEqual(to other: Self) -> Bool {
        point.x.equalMask(other.point.x) != 0 && point.y.equalMask(other.point.y) != 0
    }

    /// The compressed X9.63 form.
    var compressed: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 1 &+ C.byteCount)
        var span = bytes.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        point.writeCompressed(to: &raw)
        return bytes
    }

    /// e of SEC 1 (RFC 6979's bits2int(h) mod n): the digest's leftmost bits, as many as n has (n's bit length is a
    /// whole number of bytes on both curves), as an integer, reduced mod n (a digest of n's length is below 2n). A
    /// shorter digest is its value.
    static func digestScalar(_ digest: RawSpan) -> C.Scalar {
        let count = C.byteCount
        var padded = InlineArray<48, UInt8>(repeating: 0)
        do {
            let take = min(digest.byteCount, count)
            var span = padded.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            raw.copyBytes(from: digest.extracting(first: take), toByteOffset: count &- take)
        }
        return C.Scalar(reducingBigEndian: padded.span.bytes.extracting(first: count))
    }

    /// ECDSA verification (SEC 1, 4.1.4) of a signature over a digest.
    func isValid(_ signature: ECSignatureCore<C>, digest: RawSpan) -> Bool {
        let e = Self.digestScalar(digest)
        let w = signature.s.invertedVariableTime // s is public.
        let u1 = (e * w).canonicalWords
        let u2 = (signature.r * w).canonicalWords
        return ECVerification<C>.combinationMatches(u1: u1, u2: u2, point: point, r: signature.r)
    }

    /// ECDSA verification of a signature over a message, hashed with the curve's hash.
    func isValid(_ signature: ECSignatureCore<C>, message: RawSpan) -> Bool {
        var hash = C.Hash()
        hash.update(message)
        var digest = InlineArray<64, UInt8>(repeating: 0)
        do {
            var span = digest.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            hash.finalize(into: &raw)
        }
        return isValid(signature, digest: digest.span.bytes.extracting(first: C.Hash.digestByteCount))
    }
}

// MARK: - Signatures

struct ECSignatureCore<C: PrimeCurve>: Sendable {
    /// r and s, both in [1, n − 1].
    let r: C.Scalar
    let s: C.Scalar

    init(r: C.Scalar, s: C.Scalar) {
        self.r = r
        self.s = s
    }

    /// A scalar in [1, n − 1] from a big-endian magnitude of at most ``PrimeCurve/byteCount`` significant bytes.
    static func scalar(_ magnitude: RawSpan) throws(BytesError) -> C.Scalar {
        var padded = InlineArray<48, UInt8>(repeating: 0)
        do {
            var span = padded.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            try leftPad(magnitude, to: C.byteCount, into: &raw)
        }
        guard let value = C.Scalar(bigEndian: padded.span.bytes.extracting(first: C.byteCount)), value.zeroMask == 0 else {
            throw .invalidValue
        }
        return value
    }

    /// An ECDSA-Sig-Value: SEQUENCE { INTEGER r, INTEGER s }, optionally followed by zero bytes.
    init(der: RawSpan, allowingZeroPadding: Bool) throws(BytesError) {
        var outer = AlignedBytesReader(der)
        (r, s) = try outer.readASN1(.sequence) { values throws(BytesError) in
            try (Self.scalar(values.readASN1UnsignedInteger()), Self.scalar(values.readASN1UnsignedInteger()))
        }
        if allowingZeroPadding {
            let rest = outer.remainingBytes
            for index in 0..<rest.byteCount where rest.byte(at: index) != 0 {
                throw .trailingData
            }
        } else {
            try outer.expectEnd()
        }
    }

    /// r ‖ s, each ``PrimeCurve/byteCount`` bytes (IEEE P1363).
    init(raw: RawSpan) throws(BytesError) {
        let count = C.byteCount
        guard raw.byteCount == 2 &* count else { throw .invalidValue }
        r = try Self.scalar(raw.extracting(0..<count))
        s = try Self.scalar(raw.extracting(count..<(2 &* count)))
    }

    var raw: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 2 &* C.byteCount)
        var span = bytes.mutableSpan
        var output = MutableRawSpan(mutating: &span)
        writeRaw(to: &output)
        return bytes
    }

    /// r ‖ s at the start of `output` (2 × ``PrimeCurve/byteCount`` bytes).
    func writeRaw(to output: inout MutableRawSpan) {
        r.write(bigEndianTo: &output, at: 0)
        s.write(bigEndianTo: &output, at: C.byteCount)
    }

    /// The ECDSA-Sig-Value DER, SEQUENCE { INTEGER r, INTEGER s }.
    var der: [UInt8] {
        let values = raw
        let count = C.byteCount
        let r = values.span.bytes.extracting(0..<count), s = values.span.bytes.extracting(count..<(2 &* count))
        // The sizes are known: the length first, no move.
        let contents = DERWriter.unsignedIntegerByteCount(r) &+ DERWriter.unsignedIntegerByteCount(s)
        return DERWriter.encode(maximumByteCount: DERWriter.elementByteCount(contents: contents)) { writer throws(BytesError) in
            try writer.writeASN1Header(.sequence, length: contents)
            try writer.writeASN1UnsignedInteger(r)
            try writer.writeASN1UnsignedInteger(s)
        }
    }

    /// Whether `other` has the same r and s.
    func isEqual(to other: Self) -> Bool {
        r.equalMask(other.r) != 0 && s.equalMask(other.s) != 0
    }
}

// MARK: - Private keys

struct ECPrivateKeyCore<C: PrimeCurve>: ECPrivateKeyContainer, Sendable, BitwiseCopyable {
    static var curveIdentifier: ASN1ObjectIdentifier { C.objectIdentifier }
    static var scalarByteCount: Int { C.byteCount }
    static var scalarTopByteMask: UInt8 { 0xFF }
    var x963PublicKey: [UInt8] { publicKey.x963 }

    /// The secret scalar d in [1, n − 1], canonical limbs.
    let scalar: InlineArray<6, UInt64>
    let publicKey: ECPublicKeyCore<C>

    /// d from exactly ``PrimeCurve/byteCount`` big-endian bytes, and Q = dG.
    init(scalar bytes: RawSpan) throws(BytesError) {
        // All of it with data-independent timing: d's conversions as well as dG.
        let (scalar, point) = try withDataIndependentTiming { () throws(BytesError) -> (InlineArray<6, UInt64>, AffinePoint<C>) in
            guard bytes.byteCount == C.byteCount, let value = C.Scalar(bigEndian: bytes), value.zeroMask == 0 else {
                throw .invalidValue
            }
            let scalar = value.canonicalWords
            // dG for d in [1, n − 1] is never the identity.
            guard let point = JacobianPoint<C>.multiplyGenerator(by: scalar).affine else { throw .invalidValue }
            return (scalar, point)
        }
        self.scalar = scalar
        publicKey = ECPublicKeyCore(point: point)
    }

    /// Throws unless `encoded` (an X9.63 point) is this key's public key.
    func checkPublicKey(_ encoded: RawSpan) throws(BytesError) {
        let embedded = try AffinePoint<C>(x963: encoded)
        guard embedded.x.equalMask(publicKey.point.x) != 0, embedded.y.equalMask(publicKey.point.y) != 0 else {
            throw .invalidValue
        }
    }

    /// d, big-endian, at the start of `output` (``PrimeCurve/byteCount`` bytes).
    func writeRaw(to output: inout MutableRawSpan) {
        for index in 0..<(C.byteCount / 8) {
            output.storeBytes(of: scalar[index].bigEndian, toByteOffset: C.byteCount &- 8 &* (index &+ 1), as: UInt64.self)
        }
    }

    /// Calls `body` with d, big-endian, in a stack buffer cleared afterwards.
    func withRaw<R: ~Copyable, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        // 48 bytes: P-384's; a longer curve (P-521's 66) needs a larger buffer.
        precondition(C.byteCount <= 48, "withRaw's buffer holds scalars of up to 48 bytes")
        var bytes = InlineArray<48, UInt8>(repeating: 0)
        var span = bytes.mutableSpan
        var output = MutableRawSpan(mutating: &span)
        writeRaw(to: &output)
        defer { secureZero(&output) }
        return try body(output.bytes.extracting(first: C.byteCount))
    }

    /// ECDH: the x coordinate of dQ, big-endian, at the start of `output` (``PrimeCurve/byteCount`` bytes).
    /// Constant-time in d.
    func sharedSecret(with other: ECPublicKeyCore<C>, into output: inout MutableRawSpan) {
        // Q is a valid point (checked when parsed) of prime order n, and d is in [1, n − 1]: dQ isn't the identity. The
        // secret's conversion out of Montgomery form (`write`) inside the data-independent timing too.
        withDataIndependentTiming { JacobianPoint<C>.multiply(other.point, by: scalar).affineX.write(bigEndianTo: &output, at: 0) }
    }
}

/// A NIST curve's private key as bytes: the forms it's read from and written in, the same for every curve, around the scalar d and its arithmetic, which each
/// has of its own. (P-521 is ``P521/PrivateKey`` itself, the others ``ECPrivateKeyCore``.)
protocol ECPrivateKeyContainer {
    /// The curve's object identifier, as keys name it.
    static var curveIdentifier: ASN1ObjectIdentifier { get }
    /// d's length: n's, in whole bytes.
    static var scalarByteCount: Int { get }
    /// The bits of d's first byte that n has.
    static var scalarTopByteMask: UInt8 { get }
    /// d from exactly ``scalarByteCount`` big-endian bytes, in [1, n − 1], and its public key.
    init(scalar: RawSpan) throws(BytesError)
    /// Throws unless `encoded` (an X9.63 point) is this key's public key.
    func checkPublicKey(_ encoded: RawSpan) throws(BytesError)
    /// The public key, 04 ‖ x ‖ y.
    var x963PublicKey: [UInt8] { get }
    /// Calls `body` with d, big-endian, in a stack buffer cleared afterwards.
    func withRaw<R: ~Copyable, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R
}

extension ECPrivateKeyContainer {
    /// A random key from `generator`, which must be cryptographically secure, drawn 64 bits at a time.
    init<G: RandomNumberGenerator>(using generator: inout G) {
        var bytes = InlineArray<72, UInt8>(repeating: 0)
        // The candidates (the accepted d among them) cleared on the way out, as every other copy of d is.
        defer { secureZero(&bytes) }
        while true {
            // Rejection sampling: uniform in [1, n − 1] (n is close to 2^bits on every curve, so this rarely loops).
            randomFill(&bytes, count: (Self.scalarByteCount &+ 7) & ~7, using: &generator)
            bytes[0] &= Self.scalarTopByteMask
            if let key = try? Self(scalar: bytes.span.bytes.extracting(first: Self.scalarByteCount)) {
                self = key
                return
            }
        }
    }

    /// X9.63's private form: the uncompressed public point, then d (CryptoKit's `x963Representation`). The point
    /// must be d's.
    init(x963: RawSpan) throws(BytesError) {
        let pointCount = 1 &+ 2 &* Self.scalarByteCount
        guard x963.byteCount == pointCount &+ Self.scalarByteCount else { throw .invalidValue }
        try self.init(scalar: x963.extracting(pointCount...))
        try checkPublicKey(x963.extracting(0..<pointCount))
    }

    /// SEC 1's ECPrivateKey (RFC 5915): SEQUENCE { INTEGER 1, OCTET STRING d, [0] namedCurve OPTIONAL,
    /// [1] BIT STRING publicKey OPTIONAL }.
    init(sec1 der: RawSpan) throws(BytesError) {
        var outer = AlignedBytesReader(der)
        var key = try outer.readASN1(.sequence)
        try outer.expectEnd()
        try self.init(ecPrivateKey: &key)
    }

    /// The fields of an ECPrivateKey, all of them.
    init(ecPrivateKey key: inout AlignedBytesReader) throws(BytesError) {
        guard try key.readASN1SmallInteger() == 1 else { throw .invalidValue }
        let secret = try key.readASN1Contents(.octetString)
        // SEC 1 pads d to n's length; some writers drop leading zeros.
        var padded = InlineArray<72, UInt8>(repeating: 0)
        defer { secureZero(&padded) }
        do {
            var span = padded.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            guard secret.byteCount <= Self.scalarByteCount else { throw .invalidValue }
            try leftPad(secret, to: Self.scalarByteCount, into: &raw)
        }
        try self.init(scalar: padded.span.bytes.extracting(first: Self.scalarByteCount))
        let parametersTag = ASN1Tag.contextSpecific(0, constructed: true)
        if key.nextASN1Tag == parametersTag {
            try key.readASN1(parametersTag) { parameters throws(BytesError) in
                guard try Self.curveIdentifier.matches(parameters.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
            }
        }
        let publicKeyTag = ASN1Tag.contextSpecific(1, constructed: true)
        if key.nextASN1Tag == publicKeyTag {
            var wrapper = try key.readASN1(publicKeyTag)
            try checkPublicKey(wrapper.readASN1BitString())
            try wrapper.expectEnd()
        }
        try key.expectEnd()
    }

    /// PKCS #8 (RFC 5208, 5958): SEQUENCE { INTEGER 0 or 1, AlgorithmIdentifier, OCTET STRING (an ECPrivateKey),
    /// [0] attributes OPTIONAL, [1] publicKey OPTIONAL }.
    init(pkcs8 der: RawSpan) throws(BytesError) {
        var outer = AlignedBytesReader(der)
        var info = try outer.readASN1(.sequence)
        try outer.expectEnd()
        let version = try info.readASN1SmallInteger()
        guard version == 0 || version == 1 else { throw .invalidValue }
        try readECAlgorithm(&info, curve: Self.curveIdentifier)
        try self.init(sec1: info.readASN1Contents(.octetString))
        let attributesTag = ASN1Tag.contextSpecific(0, constructed: true)
        if info.nextASN1Tag == attributesTag { _ = try info.readASN1Contents(attributesTag) }
        // OneAsymmetricKey's publicKey: [1] IMPLICIT BIT STRING, so primitive.
        let publicKeyTag = ASN1Tag.contextSpecific(1, constructed: false)
        if version == 1, info.nextASN1Tag == publicKeyTag { try checkPublicKey(info.readASN1BitString(publicKeyTag)) }
        try info.expectEnd()
    }

    /// SEC 1 or PKCS #8 DER, told apart by PKCS #8's AlgorithmIdentifier after the version.
    init(der: RawSpan) throws(BytesError) {
        var outer = AlignedBytesReader(der)
        var probe = try outer.readASN1(.sequence)
        _ = try probe.readASN1SmallInteger()
        if probe.nextASN1Tag == .sequence {
            try self.init(pkcs8: der)
        } else {
            try self.init(sec1: der)
        }
    }

    /// "EC PRIVATE KEY" (SEC 1) or "PRIVATE KEY" (PKCS #8) PEM.
    init(pem: String) throws(BytesError) {
        // The DER bound to a local first: `.span` of a throwing call's result crashes the LLVM verifier at -Onone
        // (~/Scratch/swift-bugs/28).
        // The decoded DER holds d: cleared once parsed (the PEM text, a `String`, can't be).
        var documents = try PEM.decodeAll(pem, label: "EC PRIVATE KEY")
        defer {
            for index in documents.indices {
                secureZero(&documents[index])
            }
        }
        if let der = documents.first {
            try self.init(sec1: der.span.bytes)
        } else {
            var der = try PEM.decode(pem, label: "PRIVATE KEY")
            defer { secureZero(&der) }
            try self.init(pkcs8: der.span.bytes)
        }
    }

    /// SEC 1's ECPrivateKey DER, with the named curve and the public key (as `openssl ecparam -genkey` writes it).
    /// A secret: whoever has it clears it.
    var sec1: [UInt8] {
        let point = x963PublicKey
        // Every length computed first: nothing is moved, so no stray copy of d is left in the array's spare capacity.
        let curve = DERWriter.elementByteCount(contents: Self.curveIdentifier.contents.byteCount)
        let bitString = DERWriter.elementByteCount(contents: point.count &+ 1)
        let contents = 3 &+ DERWriter.elementByteCount(contents: Self.scalarByteCount) // INTEGER 1, then d.
            &+ DERWriter.elementByteCount(contents: curve) &+ DERWriter.elementByteCount(contents: bitString)
        return withRaw { secret in
            DERWriter.encode(maximumByteCount: DERWriter.elementByteCount(contents: contents)) { writer throws(BytesError) in
                try writer.writeASN1Header(.sequence, length: contents)
                try writer.writeASN1UnsignedInteger([UInt8(1)].span.bytes)
                try writer.writeASN1(.octetString, contents: secret)
                try writer.writeASN1Header(.contextSpecific(0, constructed: true), length: curve)
                try writer.writeASN1(Self.curveIdentifier)
                try writer.writeASN1Header(.contextSpecific(1, constructed: true), length: bitString)
                try writer.writeASN1BitString(point.span.bytes)
            }
        }
    }

    /// An "EC PRIVATE KEY" PEM block of ``sec1``, the DER cleared once it's written.
    var pem: String {
        var der = sec1
        defer { secureZero(&der) }
        return PEM.encode(der.span.bytes, label: "EC PRIVATE KEY")
    }

    /// d, big-endian.
    var raw: [UInt8] { withRaw { [UInt8](copying: $0) } }
}

// MARK: - Verification's scalar multiplication

/// u₁G + u₂Q for ECDSA verification, and the comparison of its x coordinate with r. Nothing here is secret, so
/// it isn't constant-time.
enum ECVerification<C: PrimeCurve> {
    /// Whether u₁G + u₂Q isn't the identity and its x coordinate is r mod n.
    static func combinationMatches(u1: InlineArray<6, UInt64>, u2: InlineArray<6, UInt64>, point: AffinePoint<C>, r: C.Scalar) -> Bool {
        let sum = linearCombination(u1: u1, u2: u2, point: point)
        guard !sum.isIdentity else { return false }
        // x = X/Z², and x mod n = r means x = r or x = r + n (when that's below p): compare without inverting Z.
        let zSquared = sum.z.squared
        let rWords = r.canonicalWords
        guard let rField = C.Field(canonicalWords: rWords) else { return false }
        if (rField * zSquared).equalMask(sum.x) != 0 { return true }
        var rPlusN = InlineArray<6, UInt64>(repeating: 0)
        var carry: UInt64 = 0
        for index in 0..<6 {
            (rPlusN[index], carry) = addWithCarry(rWords[index], C.order[index], carry)
        }
        guard carry == 0, let wrapped = C.Field(canonicalWords: rPlusN) else { return false }
        return (wrapped * zSquared).equalMask(sum.x) != 0
    }

    /// The width of u₁'s NAF: digits below 2⁷ in magnitude, G's 64 odd multiples precomputed (``PrimeCurve/generatorTable``).
    static var generatorWidth: Int { 7 }
    /// The width of u₂'s NAF: digits below 2⁴, Q's 8 odd multiples made per verification.
    static var pointWidth: Int { 4 }

    /// u₁G + u₂Q by Shamir's trick on width-w NAFs: one chain of doublings, adding (or subtracting) an odd multiple
    /// of G (affine, from the static table) where u₁'s NAF has a digit, and of Q (affine, made here) where u₂'s does.
    static func linearCombination(u1: InlineArray<6, UInt64>, u2: InlineArray<6, UInt64>, point: AffinePoint<C>) -> JacobianPoint<C> {
        typealias Point = JacobianPoint<C>
        let bits = C.byteCount &* 8
        let gDigits = nonAdjacentForm(u1, bits: bits, width: generatorWidth)
        let qDigits = nonAdjacentForm(u2, bits: bits, width: pointWidth)
        let qTable = affineOddMultiples(of: point)
        // The pointer reads below assume all 64 odd multiples: a curve whose table is short would read past it.
        precondition(C.generatorOddMultiples.count == 64 &* 2 &* C.Field.limbCount, "The odd-multiples table has the wrong size")
        // Unsafe: G's odd multiples (literal data), read inside the closure, at indices below 64 (the NAF's digits are
        // odd and below 2⁷ in magnitude).
        return C.generatorOddMultiples.withUnsafeBufferPointer { gTable in
            let limbs = C.Field.limbCount
            var accumulator = Point.identity
            for index in (0...bits).reversed() {
                if !accumulator.isIdentity { accumulator = accumulator.doubled }
                let g = Int(gDigits[index])
                if g != 0 {
                    let entry = unsafe gTable.baseAddress! + ((g < 0 ? 0 &- g : g) &>> 1) &* 2 &* limbs
                    let x = unsafe C.Field(montgomeryLimbs: entry), y = unsafe C.Field(montgomeryLimbs: entry + limbs)
                    accumulator = accumulator.adding(AffinePoint(x: x, y: g < 0 ? y.negated : y))
                }
                let q = Int(qDigits[index])
                if q > 0 {
                    accumulator = accumulator.adding(qTable[q &>> 1])
                } else if q < 0 {
                    let entry = qTable[(0 &- q) &>> 1]
                    accumulator = accumulator.adding(AffinePoint(x: entry.x, y: entry.y.negated))
                }
            }
            return accumulator
        }
    }

    /// Q, 3Q, …, 15Q in affine coordinates, with one variable-time inversion for all eight (Montgomery's trick): the
    /// additions of ``linearCombination(u1:u2:point:)`` are then mixed, 8M + 3S against 12M + 4S, about 50 of them.
    /// (Small odd multiples of a point of prime order are never the identity: every Z is nonzero.) Out of line, and its
    /// field arithmetic in small out-of-line steps (``product(_:_:)``, ``affine(_:zInverse:)``): in this function's
    /// loops, P-384's `Residue` products kept 1,149 `InlineArray` index checks as calls (review 2026-12-24).
    @inline(never)
    static func affineOddMultiples(of point: AffinePoint<C>) -> InlineArray<8, AffinePoint<C>> {
        typealias Point = JacobianPoint<C>
        var qJacobian = InlineArray<8, Point>(repeating: .identity)
        qJacobian[0] = Point(point)
        let twice = qJacobian[0].doubled
        for index in 1..<8 {
            qJacobian[index] = qJacobian[index &- 1] + twice
        }
        var prefix = InlineArray<8, C.Field>(repeating: .one)
        var running = qJacobian[0].z
        prefix[0] = running
        for index in 1..<8 {
            running = product(running, qJacobian[index].z)
            prefix[index] = running
        }
        var inverse = running.invertedVariableTime
        var qTable = InlineArray<8, AffinePoint<C>>(repeating: point)
        for index in (1..<8).reversed() {
            let zInverse = product(inverse, prefix[index &- 1])
            inverse = product(inverse, qJacobian[index].z)
            qTable[index] = affine(qJacobian[index], zInverse: zInverse)
        }
        return qTable
    }

    /// a · b, out of line: see ``affineOddMultiples(of:)``.
    @inline(never)
    static func product(_ a: C.Field, _ b: C.Field) -> C.Field { a * b }

    /// (X·Z⁻², Y·Z⁻³) from Z⁻¹, out of line: see ``affineOddMultiples(of:)``.
    @inline(never)
    static func affine(_ point: JacobianPoint<C>, zInverse: C.Field) -> AffinePoint<C> {
        let zInverseSquared = zInverse.squared
        return AffinePoint(x: point.x * zInverseSquared, y: point.y * zInverseSquared * zInverse)
    }
}
