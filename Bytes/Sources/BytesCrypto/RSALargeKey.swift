package import Bytes

// RSA keys of more than 4,096 bits, which a few authorities and many a router have: signatures are verified with them, and nothing else is done. The arithmetic is
// `RSAModulus`', for 128 limbs; what encodings have to look like is the other keys' too.

package extension RSA {
    /// An RSA public key of 4,097 to 8,192 bits and an odd exponent from 3 to 2⁶⁴ − 1, for verifying signatures.
    ///
    /// Not ``PublicKey``, whose modulus is in the key itself: each one would be half a kilobyte larger for the sake of these. This one's is on the heap, and so is what
    /// the arithmetic works in, six times as much.
    struct LargePublicKey: Sendable, Equatable {
        private typealias Arithmetic = RSAModulus<128>
        private static var limbCount: Int { 128 }
        /// The sizes of a modulus, in bits.
        package static var modulusBitCounts: ClosedRange<Int> { (PublicKey.maximumModulusBitCount + 1)...8192 }

        /// n, 128 limbs of it, the least significant first.
        private let modulus: [UInt64]
        private let negativeInverse: UInt64
        private let publicExponent: UInt64
        package let modulusBitCount: Int
        /// As ``PublicKey/isPSSOnly`` and ``PublicKey/pssParameters``.
        private var isPSSOnly = false
        private var pssParameters: PSSParameters?

        package var modulusByteCount: Int { (modulusBitCount &+ 7) &>> 3 }

        /// A key from its modulus and exponent, big-endian magnitudes without leading zeros.
        ///
        /// - Throws: ``BytesError/invalidValue`` for a modulus that's even or of another size, and an exponent that isn't odd and from 3 to 2⁶⁴ − 1.
        package init(modulus n: RawSpan, publicExponent e: RawSpan) throws(BytesError) {
            guard n.byteCount >= 1, e.byteCount >= 1, e.byteCount <= 8 else { throw .invalidValue }
            publicExponent = e.integer(at: 0, byteCount: e.byteCount, .bigEndian)
            modulusBitCount = n.byteCount &* 8 &- n.byte(at: 0).leadingZeroBitCount
            guard publicExponent >= 3, publicExponent & 1 == 1, Self.modulusBitCounts.contains(modulusBitCount), n.byte(at: n.byteCount &- 1) & 1 == 1 else { throw .invalidValue }
            modulus = Self.limbs(n)
            negativeInverse = RSALimbs.negativeInverse(modulus[0])
        }

        /// The key of a certificate whose ``X509Certificate/publicKeyAlgorithm`` is `rsaEncryption` or `id-RSASSA-PSS`, as ``PublicKey/init(certificate:)`` reads it.
        package init(certificate: borrowing X509Certificate) throws(BytesError) {
            var parameters: PSSParameters?
            switch certificate.publicKeyAlgorithm {
            case .rsaEncryption:
                // (NULL, as RFC 3279 requires.)
                guard let null = certificate.publicKeyParameters, null.byteCount == 2, null.byte(at: 0) == ASN1Tag.null.rawValue else { throw .invalidValue }
            case .rsassaPSS:
                if let element = certificate.publicKeyParameters { parameters = try X509Certificate.pssParameters(element) }
            default:
                throw .invalidValue
            }
            self = try parseDER(certificate.publicKey, .sequence) { values throws(BytesError) in
                let n = try values.readASN1UnsignedInteger(), e = try values.readASN1UnsignedInteger()
                return try Self(modulus: n, publicExponent: e)
            }
            isPSSOnly = certificate.publicKeyAlgorithm == .rsassaPSS
            pssParameters = parameters
        }

        /// Big-endian bytes as 128 limbs.
        private static func limbs(_ bytes: RawSpan) -> [UInt64] {
            let value: InlineArray<128, UInt64> = RSALimbs.read(bigEndian: bytes)
            return (0..<limbCount).map { value[$0] }
        }

        /// s^e mod n for the signature s, big-endian in the first ``modulusByteCount`` bytes; nil if it isn't as many bytes, or not below n.
        package func publicOperation(_ signature: RawSpan) -> InlineArray<1024, UInt8>? {
            guard signature.byteCount == modulusByteCount else { return nil }
            let limbs = Self.limbCount, s = Self.limbs(signature)
            // n, s in Montgomery form, the result, s as it is (and before that the normalized n), and two blocks of scratch: as in `RSAModulus.raised`.
            var workspace: [UInt64] = []
            workspace.reserveCapacity(6 &* limbs)
            workspace += modulus
            workspace += s
            workspace.append(contentsOf: repeatElement(0, count: 4 &* limbs))
            let isBelow = workspace.withUnsafeMutableBufferPointer { buffer in
                // Unsafe (throughout): blocks of `limbs` limbs in the buffer's six (so it isn't empty), and the last two together; no pointer leaves the closure.
                let n = unsafe UnsafePointer(buffer.baseAddress.unsafelyUnwrapped), base = unsafe buffer.baseAddress.unsafelyUnwrapped + limbs
                let result = unsafe base + limbs, factor = unsafe base + 2 &* limbs, scratch = unsafe base + 3 &* limbs
                guard unsafe Arithmetic.isBelow(base, n) else { return false }
                unsafe Arithmetic.toMontgomery(base, n, significant: (modulusBitCount &+ 63) &>> 6, normalized: factor)
                for index in 0..<limbs { unsafe factor[index] = s[index] }
                unsafe Arithmetic.power(base, plain: factor, publicExponent, n, negativeInverse, scratch, into: result, finish: .variableTime)
                return true
            }
            guard isBelow else { return nil }
            var bytes = InlineArray<1024, UInt8>(repeating: 0)
            for index in 0..<modulusByteCount {
                let fromEnd = modulusByteCount &- 1 &- index
                bytes[index] = UInt8(truncatingIfNeeded: workspace[2 &* limbs &+ fromEnd &>> 3] &>> UInt64((fromEnd & 7) &* 8))
            }
            return bytes
        }

        /// As ``PublicKey/isValidSignature(_:for:digestAlgorithm:)``.
        package func isValidSignature(_ signature: RawSpan, for message: RawSpan, digestAlgorithm: DigestAlgorithm) -> Bool {
            var digest = InlineArray<64, UInt8>(repeating: 0)
            digestAlgorithm.hash(message, into: &digest)
            guard !isPSSOnly, let encoded = publicOperation(signature), let expected: InlineArray<1024, UInt8> = RSA.pkcs1Encoding(
                byteCount: modulusByteCount, digest: digest.span.bytes.extracting(first: digestAlgorithm.digestByteCount), digestAlgorithm: digestAlgorithm
            ) else { return false }
            return encoded.span.bytes.extracting(first: modulusByteCount).bytesEqual(expected.span.bytes.extracting(first: modulusByteCount))
        }

        /// As ``PublicKey/isValidPSSSignature(_:for:parameters:)``.
        package func isValidPSSSignature(_ signature: RawSpan, for message: RawSpan, parameters: PSSParameters) -> Bool {
            guard pssParameters?.allows(parameters) ?? true, var encoded = publicOperation(signature) else { return false }
            var digest = InlineArray<64, UInt8>(repeating: 0)
            parameters.digestAlgorithm.hash(message, into: &digest)
            return RSA.isPSSEncoding(&encoded, modulusBitCount: modulusBitCount, digest: digest.span.bytes.extracting(first: parameters.digestAlgorithm.digestByteCount), parameters: parameters)
        }
    }
}
