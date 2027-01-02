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
                parameters.digestAlgorithm = try reader.readASN1(hashTag) { wrapper throws(BytesError) in
                    try Self.hashAlgorithm(&wrapper)
                }
            }
            let maskTag = ASN1Tag.contextSpecific(1, constructed: true)
            if reader.nextASN1Tag == maskTag {
                parameters.maskDigestAlgorithm = try reader.readASN1(maskTag) { wrapper throws(BytesError) in
                    try wrapper.readASN1(.sequence) { mask throws(BytesError) in
                        guard try ASN1ObjectIdentifier.mgf1.matches(mask.readASN1Contents(.objectIdentifier)) else { throw .invalidValue }
                        return try Self.hashAlgorithm(&mask)
                    }
                }
            }
            let saltTag = ASN1Tag.contextSpecific(2, constructed: true)
            if reader.nextASN1Tag == saltTag {
                parameters.saltByteCount = try reader.readASN1(saltTag) { wrapper throws(BytesError) in
                    let salt = try wrapper.readASN1SmallInteger()
                    // A salt longer than the largest modulus can hold is a malformed parameter, not a mere mismatch.
                    guard salt >= 0, salt <= 512 else { throw .invalidValue }
                    return salt
                }
            }
            let trailerTag = ASN1Tag.contextSpecific(3, constructed: true)
            if reader.nextASN1Tag == trailerTag {
                try reader.readASN1(trailerTag) { wrapper throws(BytesError) in
                    guard try wrapper.readASN1SmallInteger() == 1 else { throw .invalidValue }
                }
            }
            try reader.expectEnd()
            self = parameters
        }

        /// A HashAlgorithm: SEQUENCE { hash identifier, NULL or nothing (RFC 4055, 2.1) }.
        static func hashAlgorithm(_ reader: inout AlignedBytesReader) throws(BytesError) -> DigestAlgorithm {
            try reader.readASN1(.sequence) { identifier throws(BytesError) in
                let oid = try ASN1ObjectIdentifier(contents: identifier.readASN1Contents(.objectIdentifier))
                guard let algorithm = DigestAlgorithm(hashIdentifier: oid) else { throw .invalidValue }
                if !identifier.isAtEnd {
                    guard try identifier.readASN1Contents(.null).byteCount == 0 else { throw .invalidValue }
                }
                return algorithm
            }
        }
    }
}

extension RSA {
    /// XORs MGF1(seed, count) (RFC 8017, B.2.1) into `buffer[start..<start + count]`: PSS's mask, of a digest, and OAEP's two, the second of nearly
    /// a whole block (`seed` is at most 512 bytes). It takes the same time for any seed of the same length.
    ///
    /// For SHA-256, SHA-384 and SHA-512, when seed ‖ counter fits one block with its padding (up to 55 bytes for SHA-256,
    /// 111 for the others: every digest but a SHA-384 or SHA-512 one under MGF1-SHA-256), the padded block is built once and
    /// compressed from the initial state for each counter, without a hash object's buffering and padding per block
    /// (a 4096-bit PSS verification's mask is 16 SHA-256 blocks).
    static func applyMGF1<let n: Int>(_ algorithm: DigestAlgorithm, seed: RawSpan, to buffer: inout InlineArray<n, UInt8>, start: Int, count: Int) {
        let maskCount = algorithm.digestByteCount
        let seedCount = seed.byteCount
        let inputCount = seedCount &+ 4
        let fits = algorithm == .sha256 ? inputCount <= 55 : inputCount <= 111
        switch algorithm {
        case .sha256 where fits, .sha512 where fits, .sha384 where fits:
            let wide = algorithm != .sha256
            let blockCount = wide ? 128 : 64
            var block = InlineArray<128, UInt8>(repeating: 0)
            for index in 0..<seedCount {
                block[index] = seed.byte(at: index)
            }
            block[inputCount] = 0x80
            // The message's length in bits, big-endian, in the block's last bytes (it fits two).
            let bits = inputCount &* 8
            block[blockCount &- 2] = UInt8(truncatingIfNeeded: bits &>> 8)
            block[blockCount &- 1] = UInt8(truncatingIfNeeded: bits)
            var counter: UInt32 = 0
            var offset = 0
            while offset < count {
                for index in 0..<4 {
                    block[seedCount &+ index] = UInt8(truncatingIfNeeded: counter &>> UInt32(24 &- 8 &* index))
                }
                let take = min(maskCount, count &- offset)
                if wide {
                    var state = algorithm == .sha512 ? SHA512().core.state : SHA384().core.state
                    SHA512Core.compress(&state, blocks: block.span.bytes)
                    for index in 0..<take {
                        buffer[start &+ offset &+ index] ^= UInt8(truncatingIfNeeded: state[index &>> 3] &>> UInt64(56 &- 8 &* (index & 7)))
                    }
                } else {
                    var state = SHA256().state
                    SHA256.compress(&state, blocks: block.span.bytes.extracting(first: 64))
                    for index in 0..<take {
                        buffer[start &+ offset &+ index] ^= UInt8(truncatingIfNeeded: state[index &>> 2] &>> UInt32(24 &- 8 &* (index & 3)))
                    }
                }
                offset &+= maskCount
                counter &+= 1
            }
        case .sha1, .sha224, .sha256, .sha384, .sha512:
            var input = InlineArray<516, UInt8>(repeating: 0)
            for index in 0..<seedCount {
                input[index] = seed.byte(at: index)
            }
            var counter: UInt32 = 0
            var offset = 0
            while offset < count {
                for index in 0..<4 {
                    input[seedCount &+ index] = UInt8(truncatingIfNeeded: counter &>> UInt32(24 &- 8 &* index))
                }
                var mask = InlineArray<64, UInt8>(repeating: 0)
                algorithm.hash(input.span.bytes.extracting(first: inputCount), into: &mask)
                for index in 0..<min(maskCount, count &- offset) {
                    buffer[start &+ offset &+ index] ^= mask[index]
                }
                offset &+= maskCount
                counter &+= 1
            }
        }
    }
}

public extension RSA.PublicKey {
    /// Whether `signature` is this key's RSASSA-PSS signature (RFC 8017, 8.1.2) of a message whose digest is `digest`.
    ///
    /// The signature must be exactly the modulus' byte count and below n; s^e mod n must be a well-formed EM for
    /// `parameters` (every check of EMSA-PSS-VERIFY). An `id-RSASSA-PSS` key with parameters accepts its hashes only, and
    /// a salt at least as long as its own (RFC 4055, 3.3). Allocates nothing.
    ///
    /// - Parameters:
    ///   - signature: The signature.
    ///   - digest: The message's digest, with `parameters.digestAlgorithm`.
    ///   - parameters: The hash, MGF1's hash, and the salt length the signer used.
    /// - Returns: `true` if the signature is valid.
    func isValidPSSSignature(_ signature: RawSpan, digest: RawSpan, parameters: RSA.PSSParameters) -> Bool {
        if let required = pssParameters {
            guard required.allows(parameters) else { return false }
        }
        guard digest.byteCount == parameters.digestAlgorithm.digestByteCount, signature.byteCount == modulusByteCount, parameters.saltByteCount >= 0 else { return false }
        var em = InlineArray<512, UInt8>(repeating: 0)
        let raised = switch limbCount {
        case 16: RSAModulus<16>.raised(signature, self, into: &em)
        case 24: RSAModulus<24>.raised(signature, self, into: &em)
        case 32: RSAModulus<32>.raised(signature, self, into: &em)
        case 48: RSAModulus<48>.raised(signature, self, into: &em)
        default: RSAModulus<64>.raised(signature, self, into: &em)
        }
        guard raised else { return false }
        return RSA.isPSSEncoding(&em, modulusBitCount: modulusBitCount, digest: digest, parameters: parameters)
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

extension RSA.PSSParameters {
    /// Whether a signature with `parameters` may be by a key with these (RFC 4055, 3.3): they're the same, but for the salt, which may be longer (not shorter).
    @inline(__always)
    func allows(_ parameters: RSA.PSSParameters) -> Bool {
        digestAlgorithm == parameters.digestAlgorithm && maskDigestAlgorithm == parameters.maskDigestAlgorithm && parameters.saltByteCount >= saltByteCount
    }
}

extension RSA {
    /// Whether `em`, what a signature came to, as many bytes as the modulus, is EMSA-PSS's encoding of `digest` for `parameters` (RFC 8017, 9.1.2), which are of
    /// the same hash. It's unmasked in place.
    @inline(__always)
    static func isPSSEncoding<let n: Int>(_ em: inout InlineArray<n, UInt8>, modulusBitCount: Int, digest: RawSpan, parameters: PSSParameters) -> Bool {
        let hashCount = parameters.digestAlgorithm.digestByteCount, saltCount = parameters.saltByteCount
        let k = (modulusBitCount &+ 7) &>> 3
        // (As long as a salt may be that's read from parameters, and as `message` below has room for; a smaller modulus has none for a longer one.)
        guard n <= 512 || (saltCount >= 0 && saltCount <= 512) else { return false }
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
        var seed = InlineArray<64, UInt8>(repeating: 0)
        for index in 0..<hashCount {
            seed[index] = em[start &+ dbLength &+ index]
        }
        RSA.applyMGF1(parameters.maskDigestAlgorithm, seed: seed.span.bytes.extracting(first: hashCount), to: &em, start: start, count: dbLength)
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
            message[8 &+ index] = digest.byte(at: index)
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
}
