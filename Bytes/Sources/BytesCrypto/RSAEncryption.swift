public import Bytes

// RSA encryption (RFC 8017: RSAES-OAEP, 7.1, and RSAES-PKCS1-v1_5, 7.2), as OpenSSL does it.
//
// Constant time: unlike a signature, what's raised here is a secret both ways (the padded message), so encryption, and
// the check of a decryption against the public key, use `RSAModulus.raisedInConstantTime`, not verification's
// arithmetic. Only the exponent, the modulus, and the ciphertext, which are public, are branched on. Decryption is
// signing's private operation (RSASigning.swift).
//
// What decrypting tells whoever sent the ciphertext is what breaks these schemes. OAEP: whether the block's first byte
// was 0 is enough to recover a message (Manger, 2001), so every check is made on every block, into one mask, and there's
// one error. PKCS #1 v1.5: whether the padding was right is enough (Bleichenbacher, 1998), which any error says, however
// long it takes to come; so there's none, and a block that isn't padded right decrypts to a message made from the key and
// the ciphertext, as OpenSSL does since 3.2 (draft-irtf-cfrg-rsa-guidance, "implicit rejection"), and to the same one.

public extension RSA {
    /// How a message is padded before it's encrypted.
    enum EncryptionPadding: Sendable, Hashable {
        /// RSAES-OAEP (RFC 8017, 7.1), with MGF1: what to use. OpenSSL's `RSA_PKCS1_OAEP_PADDING` is `.oaep(hash: .sha1)`,
        /// the hash its default. (SHA-1's collisions don't matter here.)
        ///
        /// - Parameters:
        ///   - hash: The label's hash, whose length is also the seed's.
        ///   - maskHash: MGF1's hash: `hash` if it's nil.
        ///   - label: What both sides have to give alike: nearly always nothing.
        case oaep(hash: DigestAlgorithm, maskHash: DigestAlgorithm? = nil, label: [UInt8] = [])
        /// RSAES-PKCS1-v1_5 (RFC 8017, 7.2), only for what already uses it. Whoever can send ciphertexts and learn whether each was padded right can
        /// decrypt any other (Bleichenbacher's attack). ``RSA/PrivateKey/decrypt(_:padding:)`` never says so, but what's done with the message may.
        case pkcs1v15
    }
}

public extension RSA.PublicKey {
    /// Encrypts `message`, so that only the private key's owner can read it.
    ///
    /// ```swift
    /// let ciphertext = try key.encrypt(message.span.bytes, padding: .oaep(hash: .sha256))
    /// ```
    ///
    /// The padding is random: the same message encrypts differently each time. It doesn't say who encrypted it.
    ///
    /// - Parameters:
    ///   - message: The message. With OAEP, up to the modulus' byte count less two digests and 2 bytes (214 for a 2048-bit key and SHA-1); with
    ///     PKCS #1 v1.5, less 11 (245).
    ///   - padding: The padding.
    /// - Returns: The ciphertext, the modulus' byte count.
    /// - Throws: ``BytesError/invalidValue`` for a message that's too long, or a key for RSASSA-PSS signatures only.
    func encrypt(_ message: RawSpan, padding: RSA.EncryptionPadding) throws(BytesError) -> [UInt8] {
        guard !isPSSOnly, let maximum = maximumMessageByteCount(padding), message.byteCount <= maximum else { throw .invalidValue }
        return erasingDeadStack {
            var block = InlineArray<512, UInt8>(repeating: 0)
            switch padding {
            case let .oaep(hash, maskHash, label): encodeOAEP(message, hash, maskHash ?? hash, label.span.bytes, into: &block)
            case .pkcs1v15: encodePKCS1(message, into: &block)
            }
            var output = InlineArray<512, UInt8>(repeating: 0)
            raiseInConstantTime(RSALimbs.read(bigEndian: block.span.bytes.extracting(first: modulusByteCount)), into: &output)
            secureZero(&block)
            var ciphertext = [UInt8](repeating: 0, count: modulusByteCount)
            for index in ciphertext.indices {
                ciphertext[index] = output[index]
            }
            return ciphertext
        }
    }
}

extension RSA.PublicKey {
    /// The longest message `padding` leaves room for; nil if the modulus is too short for the padding alone.
    func maximumMessageByteCount(_ padding: RSA.EncryptionPadding) -> Int? {
        let count = switch padding {
        case let .oaep(hash, _, _): modulusByteCount &- 2 &* hash.digestByteCount &- 2
        case .pkcs1v15: modulusByteCount &- 11
        }
        return count >= 0 ? count : nil
    }

    /// EME-OAEP's encoding (RFC 8017, 7.1.1): 00 ‖ masked seed ‖ masked (Hash(label) ‖ 00 … 00 ‖ 01 ‖ message).
    private func encodeOAEP(_ message: RawSpan, _ hash: RSA.DigestAlgorithm, _ maskHash: RSA.DigestAlgorithm, _ label: RawSpan, into block: inout InlineArray<512, UInt8>) {
        let k = modulusByteCount, hashCount = hash.digestByteCount
        var seed = InlineArray<64, UInt8>(repeating: 0)
        var generator = SystemRandomNumberGenerator()
        randomFill(&seed, count: 64, using: &generator)
        var labelHash = InlineArray<64, UInt8>(repeating: 0)
        hash.hash(label, into: &labelHash)
        for index in 0..<hashCount {
            block[1 &+ index] = seed[index]
            block[1 &+ hashCount &+ index] = labelHash[index]
        }
        let start = k &- message.byteCount
        block[start &- 1] = 1
        for index in 0..<message.byteCount {
            block[start &+ index] = message.byte(at: index)
        }
        RSA.applyOAEPMask(maskHash, to: &block, hashCount: hashCount, count: k, isSeedFirst: false)
        secureZero(&seed)
    }

    /// EME-PKCS1-v1_5's encoding (RFC 8017, 7.2.1): 00 ‖ 02 ‖ at least 8 random bytes, none of them 0 ‖ 00 ‖ message.
    private func encodePKCS1(_ message: RawSpan, into block: inout InlineArray<512, UInt8>) {
        let start = modulusByteCount &- message.byteCount
        var generator = SystemRandomNumberGenerator()
        randomFill(&block, count: 512, using: &generator)
        for index in 2..<(start &- 1) {
            while block[index] == 0 {
                block[index] = UInt8(truncatingIfNeeded: generator.next())
            }
        }
        block[0] = 0
        block[1] = 2
        block[start &- 1] = 0
        for index in 0..<message.byteCount {
            block[start &+ index] = message.byte(at: index)
        }
    }

    /// m^e mod n, big-endian in the first ``modulusByteCount`` bytes of `output`, for a secret m below n.
    func raiseInConstantTime(_ m: InlineArray<64, UInt64>, into output: inout InlineArray<512, UInt8>) {
        withDataIndependentTiming {
            switch limbCount {
            case 16: RSAModulus<16>.raisedInConstantTime(m, self, into: &output)
            case 24: RSAModulus<24>.raisedInConstantTime(m, self, into: &output)
            case 32: RSAModulus<32>.raisedInConstantTime(m, self, into: &output)
            case 48: RSAModulus<48>.raisedInConstantTime(m, self, into: &output)
            default: RSAModulus<64>.raisedInConstantTime(m, self, into: &output)
            }
        }
    }
}

public extension RSA.PrivateKey {
    /// Decrypts what ``RSA/PublicKey/encrypt(_:padding:)`` made for this key.
    ///
    /// ```swift
    /// let message = try key.decrypt(ciphertext.span.bytes, padding: .oaep(hash: .sha256))
    /// message.withBytes { bytes in … }
    /// ```
    ///
    /// With OAEP, a ciphertext that was changed, or made for another key, hash, or label, is an error, always the same one after the same work.
    ///
    /// With PKCS #1 v1.5 it's no error, as in OpenSSL since 3.2: what comes back then is a message of random length and contents, the same each time for
    /// this key and ciphertext, in the time a real one takes. An error would be all that Bleichenbacher's attack needs, and few callers could hide it. So a message
    /// has to be checked for what it should say, and one that doesn't say it answered like any other that's refused.
    ///
    /// Either way the message's length isn't hidden.
    ///
    /// - Parameters:
    ///   - ciphertext: The ciphertext: exactly the modulus' byte count.
    ///   - padding: How it was padded.
    /// - Returns: The message.
    /// - Throws: ``BytesError/invalidValue`` for a ciphertext of another length or not below the modulus, or a
    ///   result that fails the check against the public key (a fault); ``BytesError/mismatch`` for OAEP padding that isn't right.
    func decrypt(_ ciphertext: RawSpan, padding: RSA.EncryptionPadding) throws(BytesError) -> SecretBytes {
        // (All of it public. The depth: as for signing.)
        guard ciphertext.byteCount == publicKey.modulusByteCount else { throw .invalidValue }
        let c: InlineArray<64, UInt64> = RSALimbs.read(bigEndian: ciphertext)
        guard RSAPrimeArithmetic.isBelow(c, publicKey.modulus, publicKey.limbCount) else { throw .invalidValue }
        return try erasingDeadStack(depth: 48 << 10) { () throws(BytesError) in
            // (The padding as well as the exponentiation: which bytes of it are what is what Bleichenbacher's attack asks.)
            try withDataIndependentTiming { () throws(BytesError) in
                var block = InlineArray<512, UInt8>(repeating: 0)
                defer { secureZero(&block) }
                try decryptBlock(c, ciphertext, into: &block)
                return switch padding {
                case let .oaep(hash, maskHash, label): try decodeOAEP(&block, hash, maskHash ?? hash, label.span.bytes)
                case .pkcs1v15: decodePKCS1(&block, ciphertext)
                }
            }
        }
    }
}

extension RSA.PrivateKey {
    /// c^d mod n, big-endian in the first k bytes of `block`, checked against the public key.
    private func decryptBlock(_ c: InlineArray<64, UInt64>, _ ciphertext: RawSpan, into block: inout InlineArray<512, UInt8>) throws(BytesError) {
        let k = publicKey.modulusByteCount
        var m = privateOperation(c)
        defer { secureZero(&m) }
        // m^e must give c back, as in signing; m, here, is a secret.
        var check = InlineArray<512, UInt8>(repeating: 0)
        publicKey.raiseInConstantTime(m, into: &check)
        guard constantTimeEquals(check.span.bytes.extracting(first: k), ciphertext) else { throw .invalidValue }
        RSALimbs.write(m, byteCount: k, into: &block)
    }

    /// EME-OAEP's decoding (RFC 8017, 7.1.2, step 3): every check made whatever the others said, into one mask.
    private func decodeOAEP(_ block: inout InlineArray<512, UInt8>, _ hash: RSA.DigestAlgorithm, _ maskHash: RSA.DigestAlgorithm, _ label: RawSpan) throws(BytesError) -> SecretBytes {
        let k = publicKey.modulusByteCount, hashCount = hash.digestByteCount
        RSA.applyOAEPMask(maskHash, to: &block, hashCount: hashCount, count: k, isSeedFirst: true)
        var labelHash = InlineArray<64, UInt8>(repeating: 0)
        hash.hash(label, into: &labelHash)
        // 00 ‖ seed ‖ Hash(label) ‖ 00 … 00 ‖ 01 ‖ message.
        var wrong = UInt64(block[0])
        for index in 0..<hashCount {
            wrong |= UInt64(block[1 &+ hashCount &+ index] ^ labelHash[index])
        }
        // All ones until the 01, and where the message starts: after it.
        var isPadding = UInt64.max, start: UInt64 = 0
        for index in (1 &+ 2 &* hashCount)..<k {
            let byte = UInt64(block[index]), isOne = zeroMask(byte ^ 1)
            start |= UInt64(index &+ 1) & isPadding & isOne
            wrong |= isPadding & ~isOne & byte
            isPadding &= ~isOne
        }
        guard wrong | isPadding == 0 else { throw .mismatch }
        return SecretBytes(copying: block.span.bytes.extracting(Int(start)..<k))
    }

    /// EME-PKCS1-v1_5's decoding (RFC 8017, 7.2.2, step 3), or, of a block that isn't padded right, the message that stands for it: both are made, and which one
    /// it is is only a mask.
    private func decodePKCS1(_ block: inout InlineArray<512, UInt8>, _ ciphertext: RawSpan) -> SecretBytes {
        let k = publicKey.modulusByteCount
        var synthetic = InlineArray<512, UInt8>(repeating: 0)
        defer { secureZero(&synthetic) }
        let syntheticCount = syntheticMessage(for: ciphertext, into: &synthetic)
        // 00 ‖ 02 ‖ at least 8 bytes, none of them 0 ‖ 00 ‖ message.
        var wrong = UInt64(block[0]) | UInt64(block[1] ^ 2)
        for index in 2..<10 {
            wrong |= zeroMask(UInt64(block[index]))
        }
        var isPadding = UInt64.max, start: UInt64 = 0
        for index in 10..<k {
            let isZero = zeroMask(UInt64(block[index]))
            start |= UInt64(index &+ 1) & isPadding & isZero
            isPadding &= ~isZero
        }
        let isRight = zeroMask(wrong | isPadding)
        start = (start & isRight) | (UInt64(k &- syntheticCount) & ~isRight)
        Self.keep(&block, where: isRight, else: synthetic.span.bytes.extracting(first: k))
        return SecretBytes(copying: block.span.bytes.extracting(Int(start)..<k))
    }

    /// Leaves `block` as it is where `mask` is all ones, and makes it `other` where it's 0, reading both whichever it is.
    @inline(never)
    private static func keep(_ block: inout InlineArray<512, UInt8>, where mask: UInt64, else other: RawSpan) {
        // (Through a function LLVM can't see into: knowing that the mask is one of two values, it chose between the two addresses instead, and read only
        // that block, which the cache remembers. The codegen gate looks for that.)
        let mask = UInt8(truncatingIfNeeded: opaque(mask))
        var span = block.mutableSpan
        for index in 0..<other.byteCount {
            span[index] = (span[index] & mask) | (other.byte(at: index) & ~mask)
        }
    }

    /// `mask`, which its caller doesn't know.
    @inline(never) @_optimize(none)
    private static func opaque(_ mask: UInt64) -> UInt64 { mask }

    /// The message that stands for `ciphertext` if it isn't padded right: the last bytes of `block`'s first k, as many as it returns
    /// (draft-irtf-cfrg-rsa-guidance, 7.2 and 7.3; OpenSSL's `ossl_rsa_padding_check_PKCS1_type_2`).
    private func syntheticMessage(for ciphertext: RawSpan, into block: inout InlineArray<512, UInt8>) -> Int {
        let k = publicKey.modulusByteCount
        var key = HashAlgorithm.sha256.authenticationCode(for: ciphertext, key: secret.value.exponentDigest.span.bytes)
        defer { secureZero(&key) }
        Self.expand(key.bytes, "message", byteCount: k, into: &block)
        // The length: the last of 128 candidates that's in range, each cut to the bits the range takes.
        var candidates = InlineArray<512, UInt8>(repeating: 0)
        defer { secureZero(&candidates) }
        Self.expand(key.bytes, "length", byteCount: 256, into: &candidates)
        let limit = UInt64(k &- 10), mask = UInt64.max &>> UInt64(limit.leadingZeroBitCount)
        var count: UInt64 = 0
        for index in stride(from: 0, to: 256, by: 2) {
            let candidate = (UInt64(candidates[index]) &<< 8 | UInt64(candidates[index &+ 1])) & mask
            // All ones if it's below the limit: the difference is negative.
            let isBelow = 0 &- ((candidate &- limit) &>> 63)
            count = (candidate & isBelow) | (count & ~isBelow)
        }
        return Int(count)
    }

    /// The draft's pseudorandom function: HMAC-SHA256 of a counter, the label, and the output's length in bits (each number 2 bytes, big-endian), as many
    /// times as it takes.
    private static func expand(_ key: RawSpan, _ label: StaticString, byteCount: Int, into output: inout InlineArray<512, UInt8>) {
        var input = InlineArray<16, UInt8>(repeating: 0)
        let labelCount = label.utf8CodeUnitCount, bits = byteCount &* 8
        for index in 0..<labelCount {
            // Unsafe: within the literal, which is always there. (ASCII: it has a pointer.)
            input[2 &+ index] = unsafe label.utf8Start[index]
        }
        input[2 &+ labelCount] = UInt8(truncatingIfNeeded: bits &>> 8)
        input[3 &+ labelCount] = UInt8(truncatingIfNeeded: bits)
        for block in 0..<((byteCount &+ 31) &>> 5) {
            input[1] = UInt8(truncatingIfNeeded: block)
            var code = HashAlgorithm.sha256.authenticationCode(for: input.span.bytes.extracting(first: 4 &+ labelCount), key: key)
            for index in 0..<min(32, byteCount &- block &* 32) {
                output[block &* 32 &+ index] = code.storage[index]
            }
            secureZero(&code)
        }
    }
}

private extension RSA {
    /// OAEP's two masks on a block of `count` bytes, 00 ‖ seed (`hashCount` bytes) ‖ data: MGF1 of the seed on the data, and of the masked data on the
    /// seed; the seed's first to take them off.
    static func applyOAEPMask(_ algorithm: DigestAlgorithm, to block: inout InlineArray<512, UInt8>, hashCount: Int, count: Int, isSeedFirst: Bool) {
        let data = 1 &+ hashCount
        for step in 0..<2 {
            var copy = block
            if (step == 0) == isSeedFirst {
                applyMGF1(algorithm, seed: copy.span.bytes.extracting(data..<count), to: &block, start: 1, count: hashCount)
            } else {
                applyMGF1(algorithm, seed: copy.span.bytes.extracting(1..<data), to: &block, start: data, count: count &- data)
            }
            secureZero(&copy)
        }
    }
}

extension RSAModulus {
    /// m^e mod n for a secret m below n, big-endian in the first ``RSA/PublicKey/modulusByteCount`` bytes of `output`: ``raised(_:_:into:)`` in constant time, for
    /// what's public to verification and isn't to encryption. Montgomery form comes from a product with R² mod n, itself from two of the long divisions,
    /// which are variable-time, on public values: 1·R mod n, then R·R.
    @inline(never)
    static func raisedInConstantTime(_ m: InlineArray<64, UInt64>, _ key: borrowing RSA.PublicKey, into output: inout InlineArray<512, UInt8>) {
        let exponent = key.publicExponent, inverse = key.negativeInverse
        let significant = (key.modulusBitCount &+ 63) &>> 6
        var result = InlineArray<64, UInt64>(repeating: 0)
        // Unsafe: a workspace of six blocks of `limbs` limbs, for the closure only (the pointer doesn't escape it).
        unsafe withWorkspace(key.modulus) { workspace in
            // Unsafe (throughout): blocks of the workspace, indices below `limbs` (the products' scratch `t`, blocks 4 and 5, below 2·limbs).
            let n = unsafe UnsafePointer(workspace)
            let base = unsafe workspace + limbs, x = unsafe workspace + 2 &* limbs, plain = unsafe workspace + 3 &* limbs
            let t = unsafe workspace + 4 &* limbs
            unsafe base[0] = 1
            unsafe toMontgomery(base, n, significant: significant, normalized: plain)
            unsafe toMontgomery(base, n, significant: significant, normalized: plain)
            for index in 0..<limbs {
                unsafe plain[index] = m[index]
            }
            unsafe multiply(base, plain, n, inverse, t, into: base, finish: .constantTime)
            unsafe power(base, plain: plain, exponent, n, inverse, t, into: x, finish: .constantTime)
            for index in 0..<limbs {
                result[index] = unsafe x[index]
            }
            // Unsafe: the workspace's own six blocks, wiped of the message.
            unsafe secureZero(UnsafeMutableRawBufferPointer(start: workspace, count: 6 &* limbs &* 8))
        }
        RSALimbs.write(result, byteCount: key.modulusByteCount, into: &output)
    }
}
