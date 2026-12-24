public import Bytes

// P-521 (secp521r1): y² = x³ − 3x + b over the integers mod p = 2⁵²¹ − 1, of prime order n. Its own types rather than
// the generic `PrimeCurve` code of NISTCurves.swift and ECKeys.swift, whose scalars and coordinates are at most six
// 64-bit limbs (384 bits); the formulas and the constant-time ladder are the same as theirs.
//
// - ECDH, key generation, public keys and signing's k·G: signed 5-bit Booth windows (105 of them) over a table of
//   1P…16P read under masks, the special cases chosen by masks (`P521Point.multiply`). n ≡ 9 mod 32, so unlike P-256
//   and P-384 the last window's addition can be a doubling (k ≡ 2d for its digit d): the doubling is computed and
//   selected there.
// - Verification, public: width-5 NAFs of u₁ and u₂ over odd multiples of G and Q, formulas that branch.
// - ECDSA with RFC 6979's nonces (HMAC_DRBG over the message's hash, SHA-512 for the curve), hedged with random data
//   by default.

// MARK: - Points

/// A point (X : Y : Z), x = X/Z², y = Y/Z³; Z = 0 is the identity.
struct P521Point: Sendable {
    typealias Field = P521Field

    var x: Field
    var y: Field
    var z: Field

    @inline(__always)
    init(x: Field, y: Field, z: Field) {
        self.x = x
        self.y = y
        self.z = z
    }

    static var identity: Self { Self(x: .one, y: .one, z: .zero) }

    /// The generator.
    static var generator: (x: Field, y: Field) {
        // Gx and Gy (SEC 2, 2.6.1), big-endian words.
        let gx: InlineArray<9, UInt64> = [
            0xF97E_7E31_C2E5_BD66, 0x3348_B3C1_856A_429B, 0xFE1D_C127_A2FF_A8DE, 0xA14B_5E77_EFE7_5928, 0xF828_AF60_6B4D_3DBA,
            0x9C64_8139_053F_B521, 0x9E3E_CB66_2395_B442, 0x858E_06B7_0404_E9CD, 0x0000_0000_0000_00C6,
        ]
        let gy: InlineArray<9, UInt64> = [
            0x88BE_9476_9FD1_6650, 0x353C_7086_A272_C240, 0xC550_B901_3FAD_0761, 0x97EE_7299_5EF4_2640, 0x17AF_BD17_273E_662C,
            0x98F5_4449_579B_4468, 0x5C8A_5FB4_2C7D_1BD9, 0x3929_6A78_9A3B_C004, 0x0000_0000_0000_0118,
        ]
        return (Field(limbs: P521Words.split(gx)), Field(limbs: P521Words.split(gy)))
    }

    /// b (SEC 2, 2.6.1).
    static var b: Field {
        let words: InlineArray<9, UInt64> = [
            0xEF45_1FD4_6B50_3F00, 0x3573_DF88_3D2C_34F1, 0x1652_C0BD_3BB1_BF07, 0x5619_3951_EC7E_937B, 0xB8B4_8991_8EF1_09E1,
            0xA2DA_725B_99B3_15F3, 0x929A_21A0_B685_40EE, 0x953E_B961_8E1C_9A1F, 0x0000_0000_0000_0051,
        ]
        return Field(limbs: P521Words.split(words))
    }

    /// x³ − 3x + b.
    static func rightHandSide(_ x: Field) -> Field {
        let three = Field.one.doubled + .one
        return (x.squared - three) * x + b
    }

    var isIdentity: Bool { z.zeroMask != 0 }

    var negated: Self { Self(x: x, y: y.negated, z: z) }

    /// 2P: "dbl-2001-b" for a = −3. No special case (no point has y = 0; the identity's Z stays 0).
    var doubled: Self {
        @inline(never) get {
            let delta = z.squared
            let gamma = y.squared
            let beta = x * gamma
            let product = (x - delta) * (x + delta)
            let alpha = product.doubled + product
            let fourBeta = beta.doubled.doubled
            let x3 = alpha.squared - fourBeta.doubled
            let z3 = (y + z).squared - gamma - delta
            let y3 = alpha * (fourBeta - x3) - gamma.squared.doubled.doubled.doubled
            return Self(x: x3, y: y3, z: z3)
        }
    }

    /// P + Q by "add-2007-bl" without branches, and all ones in `doubling` when P = Q (neither the identity), where
    /// the sum is garbage. P = −Q gives Z = 0, the identity.
    @inline(never)
    func addingReportingDoubling(_ q: Self) -> (sum: Self, doubling: UInt64) {
        let z1z1 = z.squared
        let z2z2 = q.z.squared
        let u1 = x * z2z2
        let u2 = q.x * z1z1
        let s1 = y * q.z * z2z2
        let s2 = q.y * z * z1z1
        let h = u2 - u1
        let r = (s2 - s1).doubled
        let i = h.doubled.squared
        let j = h * i
        let v = u1 * i
        let x3 = r.squared - j - v.doubled
        let y3 = r * (v - x3) - (s1 * j).doubled
        let z3 = ((z + q.z).squared - z1z1 - z2z2) * h
        return (Self(x: x3, y: y3, z: z3), h.zeroMask & r.zeroMask)
    }

    @inline(__always)
    static func select(_ a: Self, _ b: Self, mask: UInt64) -> Self {
        Self(x: .select(a.x, b.x, mask: mask), y: .select(a.y, b.y, mask: mask), z: .select(a.z, b.z, mask: mask))
    }

    /// P + Q for public points: branches on the identity and on equal points.
    static func +(p: Self, q: Self) -> Self {
        if p.isIdentity { return q }
        if q.isIdentity { return p }
        let (sum, doubling) = p.addingReportingDoubling(q)
        return doubling != 0 ? p.doubled : sum
    }

    /// The 6 bits 5·window − 1 … 5·window + 4 of a scalar of nine limbs (bit −1 is 0).
    @inline(__always)
    static func windowBits(_ scalar: InlineArray<9, UInt64>, window: Int) -> UInt64 {
        let start = 5 &* window &- 1
        if start < 0 { return (scalar[0] &<< 1) & 0x3F }
        let limb = start &>> 6, shift = start & 63
        guard limb < 9 else { return 0 }
        var value = scalar[limb] &>> UInt64(shift)
        if shift > 58, limb &+ 1 < 9 { value |= scalar[limb &+ 1] &<< UInt64(64 &- shift) }
        return value & 0x3F
    }

    /// k·P in constant time, for k below n (canonical words): as `JacobianPoint.multiply` (NISTCurves.swift), 105
    /// windows of five doublings and one addition.
    static func multiply(x px: Field, y py: Field, by scalar: InlineArray<9, UInt64>) -> Self {
        var table = InlineArray<17, Self>(repeating: .identity)
        table[1] = Self(x: px, y: py, z: .one)
        for index in 2...16 {
            // Small multiples of a point of prime order are distinct and never the identity.
            table[index] = index & 1 == 0 ? table[index &>> 1].doubled : table[index &- 1].addingReportingDoubling(table[1]).sum
        }
        var accumulator = Self.identity
        let windows = 105
        for window in (0..<windows).reversed() {
            if window != windows &- 1 {
                accumulator = accumulator.doubled.doubled.doubled.doubled.doubled
            }
            let bits = windowBits(scalar, window: window)
            let sign = ~((bits &>> 5) &- 1)
            var digit = (64 &- bits &- 1) & sign | bits & ~sign
            digit = (digit &>> 1) &+ (digit & 1)
            var entry = Self.identity
            for index in 1...16 {
                entry = select(entry, table[index], mask: zeroMask(UInt64(index) ^ digit))
            }
            entry = Self(x: entry.x, y: Field.select(entry.y, entry.y.negated, mask: 0 &- (sign & 1)), z: entry.z)
            let (sum, doubling) = accumulator.addingReportingDoubling(entry)
            var result = sum
            if window == 0 {
                // Reachable for P-521 (n ≡ 9 mod 32): the accumulator equal to the entry.
                result = select(sum, accumulator.doubled, mask: doubling)
            }
            result = select(result, entry, mask: accumulator.z.zeroMask)
            accumulator = select(result, accumulator, mask: zeroMask(digit))
        }
        return accumulator
    }

    /// The affine coordinates, or nil for the identity (constant-time but for that answer).
    var affine: (x: Field, y: Field)? {
        let inverse = z.inverted
        guard z.zeroMask == 0 else { return nil }
        let inverseSquared = inverse.squared
        return (x * inverseSquared, y * inverseSquared * inverse)
    }

    /// The width-5 NAF of a scalar below 2⁵²¹: 522 digits, odd or 0, in (−16, 16), least significant first.
    /// Variable time: for public scalars.
    static func nonAdjacentForm(_ scalar: InlineArray<9, UInt64>) -> InlineArray<523, Int8> {
        var digits = InlineArray<523, Int8>(repeating: 0)
        var k = scalar
        var index = 0
        while k.orAll != 0 {
            var digit: Int64 = 0
            if k[0] & 1 == 1 {
                digit = Int64(k[0] & 31)
                if digit >= 16 { digit &-= 32 }
                // k − digit: subtract a small positive, or add a small one for a negative digit.
                if digit > 0 {
                    _ = k.subtract(Self.small(UInt64(digit)))
                } else {
                    _ = k.add(Self.small(UInt64(0 &- digit)))
                }
            }
            digits[index] = Int8(truncatingIfNeeded: digit)
            k.shiftRightOne(top: 0)
            index &+= 1
        }
        return digits
    }

    @inline(__always)
    static func small(_ value: UInt64) -> InlineArray<9, UInt64> {
        var words = InlineArray<9, UInt64>(repeating: 0)
        words[0] = value
        return words
    }

    /// u₁G + u₂Q for verification (public values), by Shamir's trick on width-5 NAFs.
    static func linearCombination(u1: InlineArray<9, UInt64>, u2: InlineArray<9, UInt64>, qx: Field, qy: Field) -> Self {
        let g = generator
        let gDigits = nonAdjacentForm(u1), qDigits = nonAdjacentForm(u2)
        var gTable = InlineArray<8, Self>(repeating: .identity)
        var qTable = InlineArray<8, Self>(repeating: .identity)
        gTable[0] = Self(x: g.x, y: g.y, z: .one)
        qTable[0] = Self(x: qx, y: qy, z: .one)
        let gTwice = gTable[0].doubled, qTwice = qTable[0].doubled
        for index in 1..<8 {
            gTable[index] = gTable[index &- 1] + gTwice
            qTable[index] = qTable[index &- 1] + qTwice
        }
        var accumulator = Self.identity
        for index in (0..<523).reversed() {
            if !accumulator.isIdentity { accumulator = accumulator.doubled }
            let gd = Int(gDigits[index]), qd = Int(qDigits[index])
            if gd > 0 {
                accumulator = accumulator + gTable[gd &>> 1]
            } else if gd < 0 {
                accumulator = accumulator + gTable[(0 &- gd) &>> 1].negated
            }
            if qd > 0 {
                accumulator = accumulator + qTable[qd &>> 1]
            } else if qd < 0 {
                accumulator = accumulator + qTable[(0 &- qd) &>> 1].negated
            }
        }
        return accumulator
    }
}

// MARK: - Encodings

/// P-521's encodings and the steps keys share.
enum P521Encoding {
    static var byteCount: Int { 66 }

    /// X9.63's uncompressed (04 ‖ x ‖ y, 133 bytes) or compressed (02/03 ‖ x, 67 bytes) point, checked on the curve.
    static func point(x963 bytes: RawSpan) throws(BytesError) -> (x: P521Field, y: P521Field) {
        guard bytes.byteCount > 0 else { throw .insufficientData }
        let prefix = bytes.byte(at: 0)
        switch prefix {
        case 0x04:
            guard bytes.byteCount == 133, let x = P521Field(bigEndian: bytes.extracting(1..<67)),
                  let y = P521Field(bigEndian: bytes.extracting(67..<133)),
                  y.squared.equalMask(P521Point.rightHandSide(x)) != 0 else { throw .invalidValue }
            return (x, y)
        case 0x02, 0x03:
            guard bytes.byteCount == 67, let x = P521Field(bigEndian: bytes.extracting(1..<67)) else { throw .invalidValue }
            let ySquared = P521Point.rightHandSide(x)
            let root = ySquared.squareRootCandidate
            guard root.squared.equalMask(ySquared) != 0 else { throw .invalidValue }
            let wantOdd = prefix == 0x03
            let y = root.isOdd == wantOdd ? root : root.negated
            guard y.isOdd == wantOdd else { throw .invalidValue }
            return (x, y)
        default:
            throw .invalidValue
        }
    }

    /// SubjectPublicKeyInfo: SEQUENCE { SEQUENCE { id-ecPublicKey, secp521r1 }, BIT STRING point }.
    static func point(subjectPublicKeyInfo der: RawSpan) throws(BytesError) -> (x: P521Field, y: P521Field) {
        try parseDER(der, .sequence) { info throws(BytesError) in
            try readAlgorithm(&info)
            return try point(x963: info.readASN1BitString())
        }
    }

    static func readAlgorithm(_ reader: inout AlignedBytesReader) throws(BytesError) {
        try reader.readASN1(.sequence) { algorithm throws(BytesError) in
            guard try ASN1ObjectIdentifier.ecPublicKey.matches(algorithm.readASN1Contents(.objectIdentifier)),
                  try ASN1ObjectIdentifier.secp521r1.matches(algorithm.readASN1Contents(.objectIdentifier))
            else { throw .invalidValue }
        }
    }

    /// bits2int(digest) mod n (RFC 6979, 2.3.2): the digest's leftmost 521 bits; shorter digests are their value.
    static func digestScalar(_ digest: RawSpan) -> P521Scalar {
        var padded = InlineArray<66, UInt8>(repeating: 0)
        let take = min(digest.byteCount, 66)
        for index in 0..<take {
            padded[66 &- take &+ index] = digest.byte(at: index)
        }
        var words = P521Words.read(padded.span.bytes)
        if digest.byteCount >= 66 {
            // 528 bits taken: drop the 7 lowest.
            for index in 0..<8 {
                words[index] = words[index] &>> 7 | words[index &+ 1] &<< 57
            }
            words[8] &>>= 7
        }
        return P521Scalar(reducing: words)
    }

    /// A scalar in [1, n − 1] from a big-endian magnitude of at most 66 significant bytes.
    static func signatureScalar(_ magnitude: RawSpan) throws(BytesError) -> P521Scalar {
        var padded = InlineArray<66, UInt8>(repeating: 0)
        do {
            var span = padded.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            try leftPad(magnitude, to: 66, into: &raw)
        }
        guard let value = P521Scalar(bigEndian: padded.span.bytes), value.zeroMask == 0 else { throw .invalidValue }
        return value
    }
}

// MARK: - The public types

/// P-521 (secp521r1): ECDH and ECDSA with SHA-512.
///
/// ```swift
/// let key = P521.PrivateKey()
/// let secret = try key.sharedSecret(with: P521.PublicKey(x963Representation: peer))   // 66 bytes
/// let signature = key.signature(for: message)                                          // SHA-512, hedged RFC 6979
/// ```
///
/// What touches a private key runs in constant time (the scalar multiplication, the inversions, RFC 6979's HMAC);
/// verification handles public values only and branches on them.
public enum P521 {
    /// A public key: a point on the curve, never the identity.
    public struct PublicKey: Sendable, Equatable {
        let x: P521Field
        let y: P521Field

        init(x: P521Field, y: P521Field) {
            self.x = x
            self.y = y
        }

        /// A key from X9.63's uncompressed form, 04 ‖ x ‖ y (133 bytes), or the compressed one, 02 or 03 ‖ x (67).
        ///
        /// - Parameter x963Representation: The encoded point.
        /// - Throws: ``BytesError/invalidValue`` for another length or form, a coordinate of p or more, or a point not on
        ///   the curve.
        public init(x963Representation: RawSpan) throws(BytesError) {
            (x, y) = try P521Encoding.point(x963: x963Representation)
        }

        /// A key from a DER SubjectPublicKeyInfo naming P-521 (either point form): a certificate's key.
        ///
        /// - Parameter derRepresentation: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another algorithm or curve, or an invalid point.
        public init(derRepresentation: RawSpan) throws(BytesError) {
            (x, y) = try P521Encoding.point(subjectPublicKeyInfo: derRepresentation)
        }

        /// A key from PEM: a "PUBLIC KEY" block.
        ///
        /// - Parameter pemRepresentation: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation: String) throws(BytesError) {
            let der = try PEM.decode(pemRepresentation, label: "PUBLIC KEY")
            try self.init(derRepresentation: der.span.bytes)
        }

        /// 04 ‖ x ‖ y without allocating: 133 bytes.
        public var x963Bytes: InlineArray<133, UInt8> {
            inlineBytes { output in
                output.storeBytes(of: 0x04, toByteOffset: 0, as: UInt8.self)
                x.write(bigEndianTo: &output, at: 1)
                y.write(bigEndianTo: &output, at: 67)
            }
        }

        /// 04 ‖ x ‖ y: 133 bytes.
        public var x963Representation: [UInt8] {
            let bytes = x963Bytes
            return (0..<133).map { bytes[$0] }
        }

        /// 02 or 03 ‖ x: 67 bytes.
        public var compressedRepresentation: [UInt8] {
            let bytes: InlineArray<67, UInt8> = inlineBytes { output in
                output.storeBytes(of: y.isOdd ? 0x03 : 0x02, toByteOffset: 0, as: UInt8.self)
                x.write(bigEndianTo: &output, at: 1)
            }
            return (0..<67).map { bytes[$0] }
        }

        /// SubjectPublicKeyInfo DER, the point uncompressed.
        public var derRepresentation: [UInt8] {
            let point = x963Representation
            let bound = point.count &+ 1 &+ 2 &* ASN1ObjectIdentifier.maximumByteCount &+ 5 &* DERWriter.headerBound
            return DERWriter.encode(maximumByteCount: bound) { writer throws(BytesError) in
                try writer.writeASN1(.sequence) { info throws(BytesError) in
                    try info.writeASN1(.sequence) { algorithm throws(BytesError) in
                        try algorithm.writeASN1(.ecPublicKey)
                        try algorithm.writeASN1(.secp521r1)
                    }
                    try info.writeASN1BitString(point.span.bytes)
                }
            }
        }

        /// A "PUBLIC KEY" PEM block of ``derRepresentation``.
        public var pemRepresentation: String {
            let der = derRepresentation
            return PEM.encode(der.span.bytes, label: "PUBLIC KEY")
        }

        /// Whether two keys are the same point.
        public static func ==(a: Self, b: Self) -> Bool { a.x.equalMask(b.x) != 0 && a.y.equalMask(b.y) != 0 }

        /// Whether `signature` is this key's ECDSA signature of a message with digest `digest` (of any hash: its
        /// leftmost 521 bits are used).
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - digest: The message's digest.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, digest: RawSpan) -> Bool {
            let e = P521Encoding.digestScalar(digest)
            let w = signature.s.inverted
            let u1 = (e * w).canonicalWords, u2 = (signature.r * w).canonicalWords
            let sum = P521Point.linearCombination(u1: u1, u2: u2, qx: x, qy: y)
            guard let point = sum.affine else { return false }
            // x mod n: x is below p < 2n.
            let reduced = P521Scalar(reducing: P521Words.join(point.x.canonicalLimbs))
            return reduced.equalMask(signature.r) != 0
        }

        /// Whether `signature` is this key's ECDSA signature of `message`, hashed with SHA-512.
        ///
        /// - Parameters:
        ///   - signature: The signature.
        ///   - message: The signed message.
        /// - Returns: `true` if the signature is valid.
        public func isValidSignature(_ signature: Signature, for message: RawSpan) -> Bool {
            var hash = SHA512()
            hash.update(message)
            let digest = hash.finalize()
            return isValidSignature(signature, digest: digest.span.bytes)
        }
    }

    /// An ECDSA signature (r, s), both in [1, n − 1].
    public struct Signature: Sendable, Equatable {
        let r: P521Scalar
        let s: P521Scalar

        init(r: P521Scalar, s: P521Scalar) {
            self.r = r
            self.s = s
        }

        /// A signature from DER: an ECDSA-Sig-Value, strictly encoded.
        ///
        /// - Parameters:
        ///   - derRepresentation: The DER.
        ///   - allowingZeroPadding: Whether zero bytes may follow the sequence.
        /// - Throws: ``BytesError`` for malformed or non-minimal DER, or r or s out of range.
        public init(derRepresentation: RawSpan, allowingZeroPadding: Bool = false) throws(BytesError) {
            var outer = AlignedBytesReader(derRepresentation)
            (r, s) = try outer.readASN1(.sequence) { values throws(BytesError) in
                try (P521Encoding.signatureScalar(values.readASN1UnsignedInteger()), P521Encoding.signatureScalar(values.readASN1UnsignedInteger()))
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

        /// A signature from r ‖ s, 66 bytes each.
        ///
        /// - Parameter rawRepresentation: 132 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or r or s out of range.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 132 else { throw .invalidValue }
            r = try P521Encoding.signatureScalar(rawRepresentation.extracting(0..<66))
            s = try P521Encoding.signatureScalar(rawRepresentation.extracting(66..<132))
        }

        /// r ‖ s without allocating: 132 bytes.
        public var rawBytes: InlineArray<132, UInt8> {
            inlineBytes { output in
                r.write(bigEndianTo: &output, at: 0)
                s.write(bigEndianTo: &output, at: 66)
            }
        }

        /// r ‖ s: 132 bytes.
        public var rawRepresentation: [UInt8] {
            let bytes = rawBytes
            return (0..<132).map { bytes[$0] }
        }

        /// The ECDSA-Sig-Value DER.
        public var derRepresentation: [UInt8] {
            let values = rawRepresentation
            let r = values.span.bytes.extracting(0..<66), s = values.span.bytes.extracting(66..<132)
            let contents = DERWriter.unsignedIntegerByteCount(r) &+ DERWriter.unsignedIntegerByteCount(s)
            return DERWriter.encode(maximumByteCount: DERWriter.elementByteCount(contents: contents)) { writer throws(BytesError) in
                try writer.writeASN1Header(.sequence, length: contents)
                try writer.writeASN1UnsignedInteger(r)
                try writer.writeASN1UnsignedInteger(s)
            }
        }

        /// Whether two signatures have the same r and s.
        public static func ==(a: Self, b: Self) -> Bool { a.r.equalMask(b.r) != 0 && a.s.equalMask(b.s) != 0 }
    }

    /// A private key d in [1, n − 1], with its public key dG.
    public struct PrivateKey: Sendable {
        /// d, canonical words.
        let scalar: InlineArray<9, UInt64>
        /// dG.
        public let publicKey: PublicKey

        /// A random key from the system's secure generator.
        public init() {
            var generator = SystemRandomNumberGenerator()
            self.init(using: &generator)
        }

        /// A random key from `generator`, which must be cryptographically secure.
        package init<G: RandomNumberGenerator>(using generator: inout G) {
            var bytes = InlineArray<72, UInt8>(repeating: 0)
            defer {
                var span = bytes.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                secureZero(&raw)
            }
            while true {
                // Rejection sampling over 521 bits: the top byte's 7 high bits cleared, d < n nearly always.
                randomFill(&bytes, count: 72, using: &generator)
                bytes[0] &= 1
                if let key = try? Self(rawRepresentation: bytes.span.bytes.extracting(first: 66)) {
                    self = key
                    return
                }
            }
        }

        /// A key from d, big-endian, 66 bytes.
        ///
        /// - Parameter bytes: 66 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, or d of 0 or n or more.
        public init(rawRepresentation bytes: RawSpan) throws(BytesError) {
            let (scalar, point) = try withDataIndependentTiming { () throws(BytesError) -> (InlineArray<9, UInt64>, (x: P521Field, y: P521Field)) in
                guard bytes.byteCount == 66, let value = P521Scalar(bigEndian: bytes), value.zeroMask == 0 else { throw .invalidValue }
                let scalar = value.canonicalWords
                let g = P521Point.generator
                guard let point = P521Point.multiply(x: g.x, y: g.y, by: scalar).affine else { throw .invalidValue }
                return (scalar, point)
            }
            self.scalar = scalar
            publicKey = PublicKey(x: point.x, y: point.y)
        }

        /// A key from X9.63's private form: 04 ‖ x ‖ y ‖ d (199 bytes), the point d's.
        ///
        /// - Parameter x963Representation: 199 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, d out of range, or a point that isn't dG.
        public init(x963Representation: RawSpan) throws(BytesError) {
            guard x963Representation.byteCount == 199 else { throw .invalidValue }
            try self.init(rawRepresentation: x963Representation.extracting(133...))
            try checkPublicKey(x963Representation.extracting(0..<133))
        }

        /// A key from DER: SEC 1's ECPrivateKey or PKCS #8's PrivateKeyInfo.
        ///
        /// - Parameter der: The DER.
        /// - Throws: ``BytesError`` for malformed DER, another curve, d out of range, or a mismatched public key.
        public init(derRepresentation der: RawSpan) throws(BytesError) {
            var outer = AlignedBytesReader(der)
            var probe = try outer.readASN1(.sequence)
            _ = try probe.readASN1SmallInteger()
            if probe.nextASN1Tag == .sequence {
                try self.init(pkcs8: der)
            } else {
                try self.init(sec1: der)
            }
        }

        /// A key from PEM: an "EC PRIVATE KEY" or a "PRIVATE KEY" block.
        ///
        /// - Parameter pem: The PEM text.
        /// - Throws: ``BytesError`` for a missing block, bad Base64, or what ``init(derRepresentation:)`` throws.
        public init(pemRepresentation pem: String) throws(BytesError) {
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

        /// SEC 1's ECPrivateKey (RFC 5915).
        init(sec1 der: RawSpan) throws(BytesError) {
            var outer = AlignedBytesReader(der)
            var key = try outer.readASN1(.sequence)
            try outer.expectEnd()
            guard try key.readASN1SmallInteger() == 1 else { throw .invalidValue }
            let secret = try key.readASN1Contents(.octetString)
            var padded = InlineArray<66, UInt8>(repeating: 0)
            defer {
                var span = padded.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                secureZero(&raw)
            }
            do {
                var span = padded.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                guard secret.byteCount <= 66 else { throw .invalidValue }
                try leftPad(secret, to: 66, into: &raw)
            }
            try self.init(rawRepresentation: padded.span.bytes)
            let parametersTag = ASN1Tag.contextSpecific(0, constructed: true)
            if key.nextASN1Tag == parametersTag {
                try key.readASN1(parametersTag) { parameters throws(BytesError) in
                    guard try ASN1ObjectIdentifier.secp521r1.matches(parameters.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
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

        /// PKCS #8 (RFC 5208, 5958).
        init(pkcs8 der: RawSpan) throws(BytesError) {
            var outer = AlignedBytesReader(der)
            var info = try outer.readASN1(.sequence)
            try outer.expectEnd()
            let version = try info.readASN1SmallInteger()
            guard version == 0 || version == 1 else { throw .invalidValue }
            try P521Encoding.readAlgorithm(&info)
            try self.init(sec1: info.readASN1Contents(.octetString))
            let attributesTag = ASN1Tag.contextSpecific(0, constructed: true)
            if info.nextASN1Tag == attributesTag { _ = try info.readASN1Contents(attributesTag) }
            let publicKeyTag = ASN1Tag.contextSpecific(1, constructed: false)
            if version == 1, info.nextASN1Tag == publicKeyTag { try checkPublicKey(info.readASN1BitString(publicKeyTag)) }
            try info.expectEnd()
        }

        /// Throws unless `encoded` (an X9.63 point) is this key's public key.
        func checkPublicKey(_ encoded: RawSpan) throws(BytesError) {
            guard try PublicKey(x963Representation: encoded) == publicKey else { throw .invalidValue }
        }

        /// d, big-endian: 66 bytes.
        public var rawRepresentation: [UInt8] {
            withRawRepresentation { raw in (0..<66).map { raw.byte(at: $0) } }
        }

        /// Calls `body` with d (66 bytes, big-endian) in a buffer cleared afterwards.
        ///
        /// - Parameter body: What reads d; the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withRawRepresentation<R: ~Copyable, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            var bytes = InlineArray<66, UInt8>(repeating: 0)
            var span = bytes.mutableSpan
            var output = MutableRawSpan(mutating: &span)
            P521Words.write(scalar, to: &output, at: 0)
            defer { secureZero(&output) }
            return try body(output.bytes)
        }

        /// SEC 1's ECPrivateKey DER, with the named curve and the public key.
        public var derRepresentation: [UInt8] {
            let point = publicKey.x963Representation
            return withRawRepresentation { secret in
                let curve = DERWriter.elementByteCount(contents: ASN1ObjectIdentifier.secp521r1.contents.byteCount)
                let bitString = DERWriter.elementByteCount(contents: point.count &+ 1)
                let contents = 3 &+ DERWriter.elementByteCount(contents: 66)
                    &+ DERWriter.elementByteCount(contents: curve) &+ DERWriter.elementByteCount(contents: bitString)
                return DERWriter.encode(maximumByteCount: DERWriter.elementByteCount(contents: contents)) { writer throws(BytesError) in
                    try writer.writeASN1Header(.sequence, length: contents)
                    try writer.writeASN1UnsignedInteger([UInt8(1)].span.bytes)
                    try writer.writeASN1(.octetString, contents: secret)
                    try writer.writeASN1Header(.contextSpecific(0, constructed: true), length: curve)
                    try writer.writeASN1(.secp521r1)
                    try writer.writeASN1Header(.contextSpecific(1, constructed: true), length: bitString)
                    try writer.writeASN1BitString(point.span.bytes)
                }
            }
        }

        /// An "EC PRIVATE KEY" PEM block of ``derRepresentation``.
        public var pemRepresentation: String {
            let der = derRepresentation
            return PEM.encode(der.span.bytes, label: "EC PRIVATE KEY")
        }

        /// ECDH: the x coordinate of d·Q. Constant-time in d. Allocates nothing.
        ///
        /// - Parameter publicKey: The other party's key.
        /// - Returns: The shared secret: 66 bytes, big-endian.
        public func sharedSecret(with publicKey: PublicKey) -> InlineArray<66, UInt8> {
            var secret = InlineArray<66, UInt8>(repeating: 0)
            var span = secret.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            withDataIndependentTiming {
                // Q is on the curve (prime order) and d in [1, n − 1]: dQ isn't the identity.
                let product = P521Point.multiply(x: publicKey.x, y: publicKey.y, by: scalar)
                (product.x * product.z.inverted.squared).write(bigEndianTo: &bytes, at: 0)
            }
            return secret
        }

        /// ECDSA signature of `message`, hashed with SHA-512, with a hedged nonce (RFC 6979's with 32 random bytes
        /// mixed in). Constant-time in the key and nonce.
        ///
        /// - Parameter message: The message.
        /// - Returns: The signature.
        public func signature(for message: RawSpan) -> Signature {
            let random = ECPrivateKeyCore<P384Curve>.freshAdditionalData
            return signature(for: message, additionalData: random.span.bytes)
        }

        /// ECDSA signature of `message`, hashed with SHA-512, with RFC 6979's nonce and `additionalData` mixed in
        /// (empty: RFC 6979's deterministic signature).
        ///
        /// - Parameters:
        ///   - message: The message.
        ///   - additionalData: Bytes mixed into the nonce.
        /// - Returns: The signature.
        public func signature(for message: RawSpan, additionalData: RawSpan) -> Signature {
            var hash = SHA512()
            hash.update(message)
            let digest = hash.finalize()
            return signature(digest: digest.span.bytes, hashedWith: SHA512.self, additionalData: additionalData)
        }

        /// ECDSA signature of a digest made with hash `H` (its leftmost 521 bits signed), the nonce RFC 6979's over
        /// `H` with `additionalData` mixed in.
        ///
        /// - Parameters:
        ///   - digest: The message's digest.
        ///   - hash: The hash that made it.
        ///   - additionalData: Bytes mixed into the nonce.
        /// - Returns: The signature.
        public func signature<H: HashFunction>(digest: RawSpan, hashedWith hash: H.Type, additionalData: RawSpan = RawSpan()) -> Signature {
            let e = P521Encoding.digestScalar(digest)
            return withDataIndependentTiming {
                var nonces = withRawRepresentation { x in P521Nonces<H>(privateKey: x, digest: e, additionalData: additionalData) }
                defer { nonces.wipe() }
                while true {
                    if let signature = signatureSteps(e: e, nonce: nonces.next()) { return signature }
                }
            }
        }

        /// The signature of a digest with a given nonce k (66 bytes, big-endian): for known-answer tests and timing
        /// checks only.
        ///
        /// - Throws: `BytesError.invalidValue` for a nonce of another length, 0, or n or more.
        package func signature(digest: RawSpan, nonce: RawSpan) throws(BytesError) -> Signature {
            guard let k = P521Scalar(bigEndian: nonce), k.zeroMask == 0,
                  let signature = withDataIndependentTiming({ signatureSteps(e: P521Encoding.digestScalar(digest), nonce: k) })
            else { throw .invalidValue }
            return signature
        }

        /// r = x(kG) mod n, s = k⁻¹(e + rd); nil if either is 0.
        func signatureSteps(e: P521Scalar, nonce k: P521Scalar) -> Signature? {
            let g = P521Point.generator
            let point = P521Point.multiply(x: g.x, y: g.y, by: k.canonicalWords)
            let x = point.x * point.z.inverted.squared
            let r = P521Scalar(reducing: P521Words.join(x.canonicalLimbs))
            let d = P521Scalar(canonicalWords: scalar)!
            let s = k.inverted * (e + r * d)
            guard r.zeroMask == 0, s.zeroMask == 0 else { return nil }
            return Signature(r: r, s: s)
        }
    }
}

/// RFC 6979's HMAC_DRBG (3.2) for P-521: qlen = 521, int2octets and bits2octets 66 bytes, a candidate the first 66
/// bytes of T shifted right by 7.
struct P521Nonces<H: HashFunction>: ~Copyable {
    var key = InlineArray<64, UInt8>(repeating: 0)
    var value = InlineArray<64, UInt8>(repeating: 1)
    var produced = false

    static var length: Int { H.digestByteCount }

    init(privateKey x: RawSpan, digest: P521Scalar, additionalData: RawSpan) {
        precondition(H.digestByteCount <= 64, "RFC 6979's K and V hold digests of up to 64 bytes")
        var octets = InlineArray<66, UInt8>(repeating: 0)
        do {
            var span = octets.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            digest.write(bigEndianTo: &raw, at: 0)
        }
        for separator: UInt8 in 0...1 {
            var mac = HMAC<H>(key: key.span.bytes.extracting(first: Self.length))
            mac.update(value.span.bytes.extracting(first: Self.length))
            mac.update(InlineArray<1, UInt8>(repeating: separator).span.bytes)
            mac.update(x)
            mac.update(octets.span.bytes)
            mac.update(additionalData)
            Self.finish(&mac, into: &key)
            Self.step(key: key, value: &value)
        }
    }

    static func step(key: InlineArray<64, UInt8>, value: inout InlineArray<64, UInt8>) {
        var mac = HMAC<H>(key: key.span.bytes.extracting(first: length))
        mac.update(value.span.bytes.extracting(first: length))
        finish(&mac, into: &value)
    }

    static func finish(_ mac: inout HMAC<H>, into output: inout InlineArray<64, UInt8>) {
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        mac.finalize(into: &raw)
        mac.wipe()
    }

    mutating func next() -> P521Scalar {
        while true {
            if produced {
                var mac = HMAC<H>(key: key.span.bytes.extracting(first: Self.length))
                mac.update(value.span.bytes.extracting(first: Self.length))
                mac.update(InlineArray<1, UInt8>(repeating: 0).span.bytes)
                Self.finish(&mac, into: &key)
                Self.step(key: key, value: &value)
            }
            produced = true
            var t = InlineArray<132, UInt8>(repeating: 0)
            defer {
                var span = t.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                secureZero(&raw)
            }
            var filled = 0
            while filled < 66 {
                Self.step(key: key, value: &value)
                for index in 0..<Self.length {
                    t[filled &+ index] = value[index]
                }
                filled &+= Self.length
            }
            var words = P521Words.read(t.span.bytes.extracting(first: 66))
            for index in 0..<8 {
                words[index] = words[index] &>> 7 | words[index &+ 1] &<< 57
            }
            words[8] &>>= 7
            if let k = P521Scalar(canonicalWords: words), k.zeroMask == 0 { return k }
        }
    }

    mutating func wipe() {
        var keySpan = key.mutableSpan
        var keyBytes = MutableRawSpan(mutating: &keySpan)
        secureZero(&keyBytes)
        var valueSpan = value.mutableSpan
        var valueBytes = MutableRawSpan(mutating: &valueSpan)
        secureZero(&valueBytes)
    }
}
