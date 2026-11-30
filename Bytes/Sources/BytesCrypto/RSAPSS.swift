public import Bytes

// RSASSA-PSS verification (RFC 8017, 8.1.2 and 9.1.2): s^e mod n is the encoded message EM, which is decoded (unlike
// PKCS #1 v1.5's, PSS's encoding can't be rebuilt: it holds a salt), each step checked as the RFC orders them. The
// parameters (message hash, MGF1's hash, salt length) are explicit: RSASSA-PSS-params from a certificate's signature
// algorithm or an `id-RSASSA-PSS` key, or the caller's. Variable-time, as verification handles public values only.

public extension RSA {
    /// RSASSA-PSS's parameters (RFC 8017, 9.1 and A.2.3): the message's hash, MGF1's hash, and the salt's length. The
    /// trailer is always 0xBC.
    struct PSSParameters: Sendable, Hashable {
        /// The hash of the message (and of M′).
        public var digestAlgorithm: DigestAlgorithm
        /// MGF1's hash.
        public var maskDigestAlgorithm: DigestAlgorithm
        /// The salt's length in bytes.
        public var saltByteCount: Int

        /// Parameters with MGF1 over the same hash and a salt as long as the digest, unless given.
        public init(digestAlgorithm: DigestAlgorithm, maskDigestAlgorithm: DigestAlgorithm? = nil, saltByteCount: Int? = nil) {
            self.digestAlgorithm = digestAlgorithm
            self.maskDigestAlgorithm = maskDigestAlgorithm ?? digestAlgorithm
            self.saltByteCount = saltByteCount ?? digestAlgorithm.digestByteCount
        }

        /// RSASSA-PSS-params' contents (the SEQUENCE's): `[0]` the hash (default SHA-1), `[1]` MGF1 with its hash
        /// (default MGF1-SHA-1), `[2]` the salt length (default 20), `[3]` the trailer field (default 1, the only one).
        /// A field given with its default value (which DER omits) is accepted.
        ///
        /// - Throws: ``BytesError`` for malformed DER, an unknown hash or mask function, a negative or oversized salt
        ///   length, or a trailer field other than 1.
        public init(der contents: RawSpan) throws(BytesError) {
            var reader = AlignedBytesReader(contents)
            var parameters = PSSParameters(digestAlgorithm: .sha1, saltByteCount: 20)
            let hashTag = ASN1Tag.contextSpecific(0, constructed: true)
            if reader.nextASN1Tag == hashTag {
                var wrapper = try AlignedBytesReader(reader.readASN1Contents(hashTag))
                parameters.digestAlgorithm = try Self.hashAlgorithm(&wrapper)
                try wrapper.expectASN1End()
            }
            let maskTag = ASN1Tag.contextSpecific(1, constructed: true)
            if reader.nextASN1Tag == maskTag {
                var wrapper = try AlignedBytesReader(reader.readASN1Contents(maskTag))
                var mask = try AlignedBytesReader(wrapper.readASN1Contents(.sequence))
                guard try ASN1ObjectIdentifier.mgf1.matches(mask.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
                parameters.maskDigestAlgorithm = try Self.hashAlgorithm(&mask)
                try mask.expectASN1End()
                try wrapper.expectASN1End()
            }
            let saltTag = ASN1Tag.contextSpecific(2, constructed: true)
            if reader.nextASN1Tag == saltTag {
                var wrapper = try AlignedBytesReader(reader.readASN1Contents(saltTag))
                let salt = try wrapper.readASN1SmallInteger()
                // A salt longer than the largest modulus can hold is a malformed parameter, not a mere mismatch.
                guard salt >= 0, salt <= 512 else { throw .invalidValue }
                parameters.saltByteCount = salt
                try wrapper.expectASN1End()
            }
            let trailerTag = ASN1Tag.contextSpecific(3, constructed: true)
            if reader.nextASN1Tag == trailerTag {
                var wrapper = try AlignedBytesReader(reader.readASN1Contents(trailerTag))
                guard try wrapper.readASN1SmallInteger() == 1 else { throw .invalidValue }
                try wrapper.expectASN1End()
            }
            try reader.expectASN1End()
            self = parameters
        }

        /// A HashAlgorithm: SEQUENCE { hash identifier, NULL or nothing (RFC 4055, 2.1) }.
        static func hashAlgorithm(_ reader: inout AlignedBytesReader) throws(BytesError) -> DigestAlgorithm {
            var identifier = try AlignedBytesReader(reader.readASN1Contents(.sequence))
            let oid = try ASN1ObjectIdentifier(contents: identifier.readASN1Contents(.objectIdentifier))
            guard let algorithm = DigestAlgorithm(hashIdentifier: oid) else { throw .invalidValue }
            if identifier.remainingByteCount > 0 {
                guard try identifier.readASN1Contents(.null).byteCount == 0 else { throw .invalidValue }
            }
            try identifier.expectASN1End()
            return algorithm
        }
    }
}

public extension RSA.PublicKey {
    /// Whether `signature` is this key's RSASSA-PSS signature (RFC 8017, 8.1.2) of a message whose digest is `digest`.
    ///
    /// The signature must be exactly ``modulusByteCount`` bytes and below n; s^e mod n must be a well-formed EM for
    /// `parameters` (every check of EMSA-PSS-VERIFY). An `id-RSASSA-PSS` key with parameters accepts its hashes only, and
    /// a salt at least as long as its own (RFC 4055, 3.3). Allocates nothing.
    ///
    /// - Parameters:
    ///   - signature: The signature.
    ///   - digest: The message's digest, with `parameters.digestAlgorithm`.
    ///   - parameters: The hash, MGF1's hash, and the salt length the signer used.
    /// - Returns: `true` if the signature is valid.
    func isValidPSSSignature(_ signature: RawSpan, digest: RawSpan, parameters: RSA.PSSParameters) -> Bool {
        // RFC 4055, 3.3: the key's parameters, but for the salt, which may be longer (not shorter).
        if let required = pssParameters {
            guard required.digestAlgorithm == parameters.digestAlgorithm, required.maskDigestAlgorithm == parameters.maskDigestAlgorithm,
                  parameters.saltByteCount >= required.saltByteCount else { return false }
        }
        let hashCount = parameters.digestAlgorithm.digestByteCount, saltCount = parameters.saltByteCount
        let k = modulusByteCount
        guard digest.byteCount == hashCount, signature.byteCount == k, saltCount >= 0 else { return false }
        var em = InlineArray<512, UInt8>(repeating: 0)
        let raised = switch limbCount {
        case 16: RSAModulus<16>.raised(signature, self, into: &em)
        case 24: RSAModulus<24>.raised(signature, self, into: &em)
        case 32: RSAModulus<32>.raised(signature, self, into: &em)
        case 48: RSAModulus<48>.raised(signature, self, into: &em)
        default: RSAModulus<64>.raised(signature, self, into: &em)
        }
        guard raised else { return false }
        // EM = I2OSP(m, emLen), emLen = ⌈emBits / 8⌉ with emBits = modBits − 1: one byte shorter than k when modBits
        // is 1 mod 8, and m's top byte must then be 0.
        let emBits = modulusBitCount &- 1
        let emLength = (emBits &+ 7) &>> 3
        let start = k &- emLength
        if start == 1, em[0] != 0 { return false }
        // Compared without a sum that could wrap: a caller's salt length near `Int.max`.
        guard saltCount <= emLength &- hashCount &- 2, em[start &+ emLength &- 1] == 0xBC else { return false }
        // maskedDB ‖ H ‖ 0xBC; the leftmost 8·emLen − emBits bits of maskedDB must be 0.
        let dbLength = emLength &- hashCount &- 1
        let topMask = UInt8(0xFF) &>> UInt8(8 &* emLength &- emBits)
        guard em[start] & ~topMask == 0 else { return false }
        // DB = maskedDB ⊕ MGF1(H, dbLen), in place; then its top bits cleared.
        var seed = InlineArray<68, UInt8>(repeating: 0)
        for index in 0..<hashCount {
            seed[index] = em[start &+ dbLength &+ index]
        }
        let maskCount = parameters.maskDigestAlgorithm.digestByteCount
        var counter: UInt32 = 0
        var offset = 0
        while offset < dbLength {
            for index in 0..<4 {
                seed[hashCount &+ index] = UInt8(truncatingIfNeeded: counter &>> UInt32(24 &- 8 &* index))
            }
            var block = InlineArray<64, UInt8>(repeating: 0)
            parameters.maskDigestAlgorithm.hash(seed.span.bytes.extracting(first: hashCount &+ 4), into: &block)
            for index in 0..<min(maskCount, dbLength &- offset) {
                em[start &+ offset &+ index] ^= block[index]
            }
            offset &+= maskCount
            counter &+= 1
        }
        em[start] &= topMask
        // DB = PS (zeros) ‖ 0x01 ‖ salt.
        let zeros = dbLength &- saltCount &- 1
        for index in 0..<zeros where em[start &+ index] != 0 {
            return false
        }
        guard em[start &+ zeros] == 0x01 else { return false }
        // H′ = Hash(0x00 × 8 ‖ mHash ‖ salt) must be H.
        var message = InlineArray<584, UInt8>(repeating: 0)
        for index in 0..<hashCount {
            message[8 &+ index] = digest.byteOffsetLoad(index)
        }
        for index in 0..<saltCount {
            message[8 &+ hashCount &+ index] = em[start &+ zeros &+ 1 &+ index]
        }
        var expected = InlineArray<64, UInt8>(repeating: 0)
        parameters.digestAlgorithm.hash(message.span.bytes.extracting(first: 8 &+ hashCount &+ saltCount), into: &expected)
        for index in 0..<hashCount where expected[index] != em[start &+ dbLength &+ index] {
            return false
        }
        return true
    }

    /// Whether `signature` is this key's RSASSA-PSS signature of `message`, hashed with `parameters.digestAlgorithm`.
    ///
    /// - Parameters:
    ///   - signature: The signature.
    ///   - message: The signed message.
    ///   - parameters: The hash, MGF1's hash, and the salt length the signer used.
    /// - Returns: `true` if the signature is valid.
    func isValidPSSSignature(_ signature: RawSpan, for message: RawSpan, parameters: RSA.PSSParameters) -> Bool {
        var digest = InlineArray<64, UInt8>(repeating: 0)
        parameters.digestAlgorithm.hash(message, into: &digest)
        return isValidPSSSignature(
            signature, digest: digest.span.bytes.extracting(first: parameters.digestAlgorithm.digestByteCount), parameters: parameters
        )
    }
}
