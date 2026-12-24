internal import Bytes

// ECDSA signing (SEC 1, 4.1.3) with RFC 6979's nonces: k from HMAC_DRBG keyed by the private key and the digest, so
// the same key and message always give the same signature, and a broken random generator can't leak the key. With
// additional data (RFC 6979, 3.6) the nonce also depends on it: random additional data makes the "hedged" form, which
// keeps determinism's protection and adds randomness's against fault attacks.
//
// What runs in constant time: everything touching d or k. HMAC over them is SHA (no data-dependent branches or
// tables); k·G is `JacobianPoint.multiplyGenerator` (the comb where the curve has one, else `multiply`; ECKeys.swift
// says how each was checked); k⁻¹ is `inverted` (P-256: safegcd, fixed rounds and divsteps; P-384: Fermat's, branching only on the public exponent); r·d
// and the sums are Montgomery arithmetic. A candidate k of 0 or n and above is rejected (RFC 6979's loop), and r or s
// of 0 retried. A candidate is n or more with probability about 2⁻³² on P-256 ((2²⁵⁶ − n)/2²⁵⁶) and 2⁻¹⁹⁴ on P-384; r
// or s is 0 with probability about 1/n. Each reveals only that it happened.

/// What RFC 6979's generator needs to know of a curve's scalars.
package protocol NonceScalar {
    /// The size of n, and of a scalar big-endian: rlen in bytes.
    static var byteCount: Int { get }
    /// All ones if self is 0, else 0: constant-time.
    var zeroMask: UInt64 { get }
    /// Writes the canonical value big-endian at `offset` in `output`: ``byteCount`` bytes.
    func write(bigEndianTo output: inout MutableRawSpan, at offset: Int)
    /// bits2int of a candidate's ``byteCount`` bytes; `nil` if that's n or more.
    init?(nonceCandidate bytes: RawSpan)
}

package extension ModularArithmetic {
    /// n's length being whole bytes, all of them.
    @inline(__always)
    init?(nonceCandidate bytes: RawSpan) { self.init(bigEndian: bytes) }
}

/// RFC 6979's HMAC_DRBG (3.2, steps b through h), producing nonces in [1, n − 1] for a curve's scalars with hash `H`.
/// `capacity` is the room for a scalar's bytes.
struct DeterministicNonces<Scalar: NonceScalar, H: HashFunction, let capacity: Int>: ~Copyable {
    /// K and V, `H.digestByteCount` bytes each.
    var key = InlineArray<64, UInt8>(repeating: 0)
    var value = InlineArray<64, UInt8>(repeating: 1)
    /// Whether a nonce was produced: the next one first updates K and V (step h.3).
    var produced = false

    static var length: Int { H.digestByteCount }

    /// Steps b–g: K = 0…, V = 1…, then two HMAC rounds over V ‖ 0x00/0x01 ‖ int2octets(x) ‖ bits2octets(h1) ‖ k'.
    init(privateKey x: RawSpan, digest: Scalar, additionalData: RawSpan) {
        precondition(H.digestByteCount <= 64 && Scalar.byteCount <= capacity, "RFC 6979's K and V hold digests of up to 64 bytes")
        var octets = InlineArray<capacity, UInt8>(repeating: 0)
        defer { secureZero(&octets) }
        do {
            var span = octets.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            digest.write(bigEndianTo: &raw, at: 0)
        }
        let h = octets.span.bytes.extracting(first: Scalar.byteCount)
        for separator: UInt8 in 0...1 {
            var mac = HMAC<H>(key: key.span.bytes.extracting(first: Self.length))
            mac.update(value.span.bytes.extracting(first: Self.length))
            mac.update(InlineArray<1, UInt8>(repeating: separator).span.bytes)
            mac.update(x)
            mac.update(h)
            mac.update(additionalData)
            Self.finish(&mac, into: &key)
            Self.step(key: key, value: &value)
        }
    }

    /// V = HMAC_K(V).
    static func step(key: InlineArray<64, UInt8>, value: inout InlineArray<64, UInt8>) {
        var mac = HMAC<H>(key: key.span.bytes.extracting(first: length))
        mac.update(value.span.bytes.extracting(first: length))
        finish(&mac, into: &value)
    }

    /// Finishes a MAC keyed with K (or holding x) into `output`, and clears the MAC's states.
    static func finish(_ mac: inout HMAC<H>, into output: inout InlineArray<64, UInt8>) {
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        mac.finalize(into: &raw)
        mac.wipe()
    }

    /// Step h: the next candidate T (V's concatenated until n's length), taken when it's in [1, n − 1].
    mutating func next() -> Scalar {
        let count = Scalar.byteCount
        while true {
            if produced {
                // K = HMAC_K(V ‖ 0x00); V = HMAC_K(V).
                var mac = HMAC<H>(key: key.span.bytes.extracting(first: Self.length))
                mac.update(value.span.bytes.extracting(first: Self.length))
                mac.update(InlineArray<1, UInt8>(repeating: 0).span.bytes)
                Self.finish(&mac, into: &key)
                Self.step(key: key, value: &value)
            }
            produced = true
            // T's first `count` bytes, all that bits2int takes, from 64-byte (SHA-512) to 20-byte (SHA-1) blocks.
            var t = InlineArray<capacity, UInt8>(repeating: 0)
            var filled = 0
            while filled < count {
                Self.step(key: key, value: &value)
                let take = min(Self.length, count &- filled)
                for index in 0..<take {
                    t[filled &+ index] = value[index]
                }
                filled &+= take
            }
            defer { secureZero(&t) }
            if let k = Scalar(nonceCandidate: t.span.bytes.extracting(first: count)), k.zeroMask == 0 { return k }
        }
    }

    /// Clears K and V (a struct's `deinit` can't write its storage: the owner calls this on every exit).
    mutating func wipe() {
        secureZero(&key)
        secureZero(&value)
    }
}

extension ECPrivateKeyCore {
    /// The signature of `message`, hashed with the curve's hash, with RFC 6979's nonce and `additionalData` mixed in.
    func signature(message: RawSpan, additionalData: RawSpan) -> ECSignatureCore<C> {
        var hash = C.Hash()
        hash.update(message)
        var digest = InlineArray<64, UInt8>(repeating: 0)
        do {
            var span = digest.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            hash.finalize(into: &raw)
        }
        return signature(
            digest: digest.span.bytes.extracting(first: C.Hash.digestByteCount), hash: C.Hash.self, additionalData: additionalData
        )
    }

    /// 32 bytes from the system's secure generator: the hedged form's additional data, four 64-bit draws (a draw
    /// per byte made 32 calls into the generator).
    static var freshAdditionalData: InlineArray<32, UInt8> {
        var bytes = InlineArray<32, UInt8>(repeating: 0)
        var generator = SystemRandomNumberGenerator()
        randomFill(&bytes, count: 32, using: &generator)
        return bytes
    }

    /// ``signature(digest:hash:additionalData:)`` with `hash` one of this library's (SHA-1, SHA-224, SHA-256, SHA-384,
    /// SHA-512), each a concrete call, so specialized, RFC 6979's HMAC included; `nil` for any other hash. For the
    /// public types' generic-over-`H` form, whose body can't be specialized for its caller's `H`. Not generic itself
    /// (the hash is matched by its metatype), so a caller with `C` concrete specializes it whatever its `H`.
    func signature(digest: RawSpan, knownHash hash: any HashFunction.Type, additionalData: RawSpan) -> ECSignatureCore<C>? {
        if hash == SHA256.self { return signature(digest: digest, hash: SHA256.self, additionalData: additionalData) }
        if hash == SHA384.self { return signature(digest: digest, hash: SHA384.self, additionalData: additionalData) }
        if hash == SHA512.self { return signature(digest: digest, hash: SHA512.self, additionalData: additionalData) }
        if hash == SHA224.self { return signature(digest: digest, hash: SHA224.self, additionalData: additionalData) }
        if hash == SHA1.self { return signature(digest: digest, hash: SHA1.self, additionalData: additionalData) }
        return nil
    }

    /// The signature of a digest with RFC 6979's nonce for hash `H` (the digest's hash), and `additionalData` (k')
    /// mixed in: empty for RFC 6979's deterministic signatures.
    ///
    /// Called with `C` and `H` both concrete (the hedged and message forms), all of it is specialized. The public
    /// types' generic-over-`H` form calls ``nonces(e:hash:additionalData:)`` and ``signature(e:nonces:)`` apart
    /// instead: Swift doesn't specialize a callee partially, so with `H` generic this whole function, the curve
    /// arithmetic included, ran unspecialized (14.9 M instructions a P-256 signature, against 2.0 M).
    func signature<H: HashFunction>(digest: RawSpan, hash: H.Type, additionalData: RawSpan) -> ECSignatureCore<C> {
        let e = ECPublicKeyCore<C>.digestScalar(digest)
        var nonces = nonces(e: e, hash: hash, additionalData: additionalData)
        defer { nonces.wipe() }
        return signature(e: e) { nonces.next() }
    }

    /// RFC 6979's nonce generator for this key, the digest's e, and hash `H`.
    func nonces<H: HashFunction>(e: C.Scalar, hash _: H.Type, additionalData: RawSpan) -> DeterministicNonces<C.Scalar, H, 48> {
        withDataIndependentTiming {
            withRaw { x in DeterministicNonces<C.Scalar, H, 48>(privateKey: x, digest: e, additionalData: additionalData) }
        }
    }

    /// The signature of e with the first nonce from `nonces` that makes r and s nonzero: the whole loop, nonce
    /// generation (HMAC over K and V, k's conversion) included, with data-independent timing.
    func signature(e: C.Scalar, nonces: () -> C.Scalar) -> ECSignatureCore<C> {
        withDataIndependentTiming {
            while true {
                if let signature = signatureSteps(e: e, nonce: nonces()) { return signature }
            }
        }
    }

    /// The signature of a digest with nonce `k` in [1, n − 1]; `nil` if r or s comes out 0 (try another nonce).
    func signature(e: C.Scalar, nonce k: C.Scalar) -> ECSignatureCore<C>? {
        withDataIndependentTiming { signatureSteps(e: e, nonce: k) }
    }

    /// `signature(e:nonce:)`'s arithmetic, which its caller runs with data-independent timing.
    @inline(__always)
    func signatureSteps(e: C.Scalar, nonce k: C.Scalar) -> ECSignatureCore<C>? {
        // r = x(k·G) mod n: x is below p, and p < 2n on both curves, so one subtraction at most.
        let x = JacobianPoint<C>.multiplyGenerator(by: k.canonicalWords).affineX.canonicalWords
        let r: C.Scalar
        if let below = C.Scalar(canonicalWords: x) {
            r = below
        } else {
            var reduced = x
            _ = reduced.subtract(C.order)
            // x − n < p − n < n.
            r = C.Scalar(canonicalWords: reduced)!
        }
        // d is in [1, n − 1], checked when the key was made.
        let d = C.Scalar(canonicalWords: scalar)!
        let s = k.inverted * (e + r * d)
        guard r.zeroMask == 0, s.zeroMask == 0 else { return nil }
        return ECSignatureCore(r: r, s: s)
    }

    /// The first `count` nonces RFC 6979 gives for this key and digest, big-endian: the retry path (step h.3) for tests.
    func nonceSequence<H: HashFunction>(digest: RawSpan, hash: H.Type, count: Int) -> [[UInt8]] {
        var nonces = nonces(e: ECPublicKeyCore<C>.digestScalar(digest), hash: hash, additionalData: RawSpan())
        defer { nonces.wipe() }
        var sequence: [[UInt8]] = []
        for _ in 0..<count {
            let k = nonces.next()
            var bytes = [UInt8](repeating: 0, count: C.byteCount)
            var span = bytes.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            k.write(bigEndianTo: &raw, at: 0)
            sequence.append(bytes)
        }
        return sequence
    }

    /// The signature of a digest with a given nonce (big-endian, ``PrimeCurve/byteCount`` bytes): for known-answer
    /// tests and timing checks, never for real signatures (a nonce used twice, or predictable, reveals the key).
    ///
    /// - Throws: ``BytesError/invalidValue`` for a nonce of another length, 0, or n or more, or one making r or s 0.
    func signature(digest: RawSpan, nonce: RawSpan) throws(BytesError) -> ECSignatureCore<C> {
        guard nonce.byteCount == C.byteCount, let k = C.Scalar(bigEndian: nonce), k.zeroMask == 0,
              let signature = signature(e: ECPublicKeyCore<C>.digestScalar(digest), nonce: k)
        else { throw .invalidValue }
        return signature
    }
}
