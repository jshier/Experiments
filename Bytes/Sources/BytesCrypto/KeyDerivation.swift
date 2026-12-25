public import Bytes

// HMAC (RFC 2104), HKDF (RFC 5869), and PBKDF2 (RFC 8018), generic over ``HashFunction``. Nothing allocates:
// digests live in fixed-size inline buffers (64 bytes, enough for SHA-512), and keyed hash states are copied
// rather than recomputed, so PBKDF2's thousands of iterations each cost two compressions per hash block.

/// The largest digest any ``HashFunction`` here produces (SHA-512's), and so the size of the inline digest
/// buffers.
@usableFromInline let maximumDigestByteCount = 64

/// A keyed message authentication code over a hash function: HMAC-SHA1 for WinZip AES and PBKDF2, HMAC-SHA256 for
/// TLS 1.3's key schedule and finished messages.
///
/// ```swift
/// var mac = HMAC<SHA256>(key: key)
/// mac.update(message)
/// let tag = mac.finalize()               // [UInt8], 32 bytes
/// ```
///
/// The key's padded inner and outer hash states are computed once, so the keyed MAC can be copied and reused for
/// many messages at the cost of hashing the messages alone.
public struct HMAC<H: HashFunction>: Sendable, BitwiseCopyable {
    /// The hash with the key's inner pad absorbed, then the message.
    @export(implementation) var inner: H
    /// The hash with the key's outer pad absorbed: the inner digest goes in last.
    @export(implementation) var outer: H

    /// A MAC keyed with `key`. Keys longer than the hash's block are hashed first, as RFC 2104 specifies.
    ///
    /// - Parameter key: The key, of any length (at least the digest's length is recommended).
    @export(implementation)
    public init(key: RawSpan) {
        var padded = InlineArray<144, UInt8>(repeating: 0) // The largest block: SHA3-224's.
        let blockByteCount = H.blockByteCount
        if key.byteCount > blockByteCount {
            var hash = H()
            hash.update(key)
            var span = padded.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            hash.finalize(into: &bytes)
            secureZero(&hash)
        } else {
            var span = padded.mutableSpan
            span.copyBytes(from: key, toByteOffset: 0)
        }
        for index in 0..<blockByteCount {
            padded[index] ^= 0x36
        }
        inner = H()
        inner.update(padded.span.bytes.extracting(first: blockByteCount))
        for index in 0..<blockByteCount {
            padded[index] ^= 0x36 ^ 0x5C
        }
        outer = H()
        outer.update(padded.span.bytes.extracting(first: blockByteCount))
        // The key, padded: cleared with a store the optimizer keeps.
        // Only the block's bytes: the rest of the buffer was never written.
        var span = padded.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        var block = bytes._mutatingExtracting(0..<blockByteCount)
        secureZero(&block)
    }

    /// Clears the keyed states (and the message's last partial block in them): for a MAC keyed with a secret, once
    /// it's done. The MAC can't be used afterwards.
    @export(implementation)
    public mutating func wipe() { secureZero(&self) }

    /// Adds `bytes` to the message.
    ///
    /// - Parameter bytes: The next bytes of the message.
    @export(implementation)
    public mutating func update(_ bytes: RawSpan) {
        inner.update(bytes)
    }

    /// Finishes the message and writes its MAC (the hash's digest size) to the start of `mac`.
    ///
    /// - Parameter mac: Room for at least `H.digestByteCount` bytes.
    @export(implementation)
    public mutating func finalize(into mac: inout MutableRawSpan) {
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        inner.finalize(into: &bytes)
        outer.update(digest.span.bytes.extracting(first: H.digestByteCount))
        // (`digest` isn't cleared: without the outer key's state it gives away neither a key nor the MAC, and that's 4% of a short MAC's instructions.)
        outer.finalize(into: &mac)
    }

    /// Finishes the message and returns its MAC.
    ///
    /// - Returns: The MAC: `H.digestByteCount` bytes.
    @export(implementation)
    public mutating func finalize() -> [UInt8] {
        var mac = [UInt8](repeating: 0, count: H.digestByteCount)
        var span = mac.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        finalize(into: &bytes)
        return mac
    }

    /// The MAC of `message` with `key`.
    ///
    /// - Parameters:
    ///   - message: The whole message.
    ///   - key: The key.
    ///   - mac: Room for at least `H.digestByteCount` bytes.
    @export(implementation)
    public static func authenticationCode(for message: RawSpan, key: RawSpan, into mac: inout MutableRawSpan) {
        var hmac = HMAC(key: key)
        hmac.update(message)
        hmac.finalize(into: &mac)
        hmac.wipe()
    }
}

public extension HMAC where H == SHA256 {
    /// Adds `firstBytes` to `first`'s message and `secondBytes` to `second`'s, hashing the two together: the same MACs
    /// as ``update(_:)`` on each, faster where the hardware has SHA instructions (one message leaves their latency idle,
    /// and the other's blocks run in it: about 1.5x the bytes a second over the blocks the two have in common). The
    /// messages can be any lengths; the longer one's other blocks are hashed alone.
    ///
    /// ```swift
    /// var first = HMAC<SHA256>(key: firstKey), second = HMAC<SHA256>(key: secondKey)
    /// HMAC.update(&first, with: firstSegment, &second, with: secondSegment)
    /// let (firstTag, secondTag) = (first.finalize(), second.finalize())
    /// ```
    ///
    /// - Parameters:
    ///   - first: A MAC.
    ///   - firstBytes: The next bytes of `first`'s message.
    ///   - second: Another MAC.
    ///   - secondBytes: The next bytes of `second`'s message.
    @export(implementation)
    static func update(_ first: inout HMAC<SHA256>, with firstBytes: RawSpan, _ second: inout HMAC<SHA256>, with secondBytes: RawSpan) {
        SHA256.update(&first.inner, with: firstBytes, &second.inner, with: secondBytes)
    }
}

/// PBKDF2 (RFC 8018, 5.2): a key from a password, made slow on purpose by iterating an HMAC. WinZip AES uses
/// PBKDF2-HMAC-SHA1 with 1,000 iterations.
public enum PBKDF2 {
    /// Derives `key.byteCount` bytes from `password` and `salt`.
    ///
    /// ```swift
    /// var key = [UInt8](repeating: 0, count: 66)
    /// var span = key.mutableSpan
    /// var bytes = MutableRawSpan(mutating: &span)
    /// PBKDF2.deriveKey(SHA1.self, password: password, salt: salt, iterations: 1000, into: &bytes)
    /// ```
    ///
    /// - Parameters:
    ///   - hash: The hash function HMAC uses.
    ///   - password: The password's bytes (UTF-8, by convention).
    ///   - salt: The salt.
    ///   - iterations: The number of HMAC iterations per block, at least 1.
    ///   - key: Where the derived key goes; its length is the key's.
    /// - Precondition: `iterations` is at least 1.
    ///
    /// Everything made of the password on the way is cleared, the stack it used too (``eraseDeadStack(depth:)``).
    @export(implementation)
    public static func deriveKey<H: HashFunction>(
        _ hash: H.Type, password: RawSpan, salt: RawSpan, iterations: Int, into key: inout MutableRawSpan
    ) {
        erasingDeadStack { derive(hash, password: password, salt: salt, iterations: iterations, into: &key) }
    }

    /// ``deriveKey(_:password:salt:iterations:into:)``, the stack left as it is: for a caller that clears it.
    @export(implementation)
    static func derive<H: HashFunction>(
        _ hash: H.Type, password: RawSpan, salt: RawSpan, iterations: Int, into key: inout MutableRawSpan
    ) {
        precondition(iterations >= 1, "PBKDF2 needs at least one iteration")
        var keyed = HMAC<H>(key: password)
        var block: UInt32 = 1
        var offset = 0
        while offset < key.byteCount {
            var chain = Chain(keyed: keyed, salt: salt, blockIndex: block)
            chain.iterate(iterations &- 1)
            let take = min(H.digestByteCount, key.byteCount &- offset)
            key.copyBytes(from: chain.t.span.bytes.extracting(first: take), toByteOffset: offset)
            chain.clear()
            offset &+= take
            block &+= 1
        }
        keyed.wipe()
    }

    /// One block of PBKDF2 (RFC 8018, 5.2: Tᵢ = U₁ ⊕ … ⊕ U_c), advanced any number of iterations at a time, its value
    /// readable at every count along the way: several keys from one chain (RAR5's key, hash key, and password check
    /// at N, N + 16, and N + 32 iterations cost N + 32 HMACs, not 3N + 48), and long derivations in steps, with a
    /// cancellation check or progress between them.
    ///
    /// ```swift
    /// var chain = PBKDF2.Chain<SHA256>(password: password, salt: salt)   // 1 iteration
    /// chain.iterate(n - 1)
    /// chain.value(into: &key)                                            // n iterations
    /// chain.iterate(16)
    /// chain.value(into: &hashKey)                                        // n + 16
    /// ```
    ///
    /// Each chain is one block of output (at most one digest); a longer key is several chains, block indices 1, 2, …,
    /// as ``deriveKey(_:password:salt:iterations:into:)`` makes them. The chain holds the password-keyed HMAC and the
    /// running values: ``wipe()`` clears them.
    public struct Chain<H: HashFunction>: Sendable {
        /// The HMAC keyed with the password.
        @export(implementation) var keyed: HMAC<H>
        /// U_c, the last HMAC (its first `H.digestByteCount` bytes).
        @export(implementation) var u: InlineArray<64, UInt8>
        /// T at `iterationCount`: U₁ ⊕ … ⊕ U_c.
        @export(implementation) var t: InlineArray<64, UInt8>
        /// The iterations so far.
        @export(implementation) var count: Int

        /// The iterations so far, c: 1 once made.
        @export(implementation)
        package var iterationCount: Int { count }

        /// The chain for block `blockIndex` of the key from `password` and `salt`, after its first iteration
        /// (U₁ = HMAC(password, salt ‖ INT(blockIndex))).
        ///
        /// - Parameters:
        ///   - password: The password's bytes (UTF-8, by convention).
        ///   - salt: The salt.
        ///   - blockIndex: Which block of the key, from 1.
        /// - Precondition: `blockIndex` is at least 1 (RFC 8018 has no block 0).
        @export(implementation)
        public init(password: RawSpan, salt: RawSpan, blockIndex: UInt32 = 1) {
            precondition(blockIndex >= 1, "PBKDF2's blocks are numbered from 1")
            self.init(keyed: HMAC(key: password), salt: salt, blockIndex: blockIndex)
        }

        /// The chain from an HMAC already keyed with the password: one per block of a long key.
        @export(implementation)
        init(keyed: HMAC<H>, salt: RawSpan, blockIndex: UInt32) {
            var first = InlineArray<64, UInt8>(repeating: 0)
            var mac = keyed
            mac.update(salt)
            let index: InlineArray<4, UInt8> = [UInt8(blockIndex >> 24), UInt8(truncatingIfNeeded: blockIndex >> 16),
                                                UInt8(truncatingIfNeeded: blockIndex >> 8), UInt8(truncatingIfNeeded: blockIndex)]
            mac.update(index.span.bytes)
            do {
                var span = first.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                mac.finalize(into: &bytes)
            }
            mac.wipe()
            self.keyed = keyed
            u = first
            t = first
            count = 1
            secureZero(&first)
        }

        /// Advances the chain `count` iterations: Uⱼ = HMAC(password, Uⱼ₋₁), each XORed into T.
        ///
        /// - Parameter count: The iterations to add, 0 or more.
        /// - Precondition: `count` is at least 0.
        @export(implementation)
        public mutating func iterate(_ count: Int) {
            precondition(count >= 0, "A chain can't go back")
            // SHA-1 and SHA-256 iterate as words (`pbkdf2Iterate`): two compressions an iteration from the keyed
            // states, no HMAC copied, buffered, padded, or byte-swapped. `keyed` is never updated after it's made, so
            // its states are each one padded key's block, as those loops need. (The type checks fold away where `H`
            // is concrete; the casts then always succeed.)
            if H.self == SHA256.self, let inner = keyed.inner as? SHA256, let outer = keyed.outer as? SHA256 {
                assert(inner.buffer.count == 0 && inner.buffer.length == 64 && outer.buffer.count == 0 && outer.buffer.length == 64,
                       "The word loop starts from states that absorbed one padded key's block, nothing more")
                SHA256.pbkdf2Iterate(inner: inner.state, outer: outer.state, u: &u, t: &t, count: count)
                self.count &+= count
                return
            }
            if H.self == SHA1.self, let inner = keyed.inner as? SHA1, let outer = keyed.outer as? SHA1 {
                assert(inner.buffer.count == 0 && inner.buffer.length == 64 && outer.buffer.count == 0 && outer.buffer.length == 64,
                       "The word loop starts from states that absorbed one padded key's block, nothing more")
                SHA1.pbkdf2Iterate(inner: inner.state, outer: outer.state, u: &u, t: &t, count: count)
                self.count &+= count
                return
            }
            // Other hashes: an HMAC an iteration.
            let digestByteCount = H.digestByteCount
            // U and T in locals for the loop (stored, they'd be written back through `self` every iteration).
            var u = u, t = t, next = keyed
            for _ in 0..<count {
                next = keyed
                next.update(u.span.bytes.extracting(first: digestByteCount))
                var span = u.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                next.finalize(into: &bytes)

                for byte in 0..<digestByteCount {
                    t[byte] ^= u[byte]
                }
            }
            self.u = u
            self.t = t
            self.count &+= count
            next.wipe()
            secureZero(&u)
            secureZero(&t)
        }

        /// Writes the start of T at `iterationCount` iterations (the block's whole value is `H.digestByteCount`
        /// bytes) to `output`, filling it.
        ///
        /// - Parameter output: Room for the value's first `output.byteCount` bytes, at most `H.digestByteCount`.
        /// - Precondition: `output.byteCount` is at most `H.digestByteCount`.
        @export(implementation)
        public func value(into output: inout MutableRawSpan) {
            precondition(output.byteCount <= H.digestByteCount, "A PBKDF2 block is one digest long")
            output.copyBytes(from: t.span.bytes.extracting(first: output.byteCount), toByteOffset: 0)
        }

        /// Clears the keyed HMAC and the chain's values, with stores the optimizer keeps, and the stack its iterations
        /// used (``eraseDeadStack(depth:)``): after its last use. The chain can't be used afterwards.
        @export(implementation)
        public mutating func wipe() {
            clear()
            eraseDeadStack()
        }

        /// ``wipe()``, the stack left as it is.
        @export(implementation)
        mutating func clear() {
            keyed.wipe()
            secureZero(&u)
            secureZero(&t)
        }
    }
}

/// HKDF (RFC 5869): extract a pseudorandom key from input keying material, then expand it into keys. TLS 1.3's
/// key schedule is built from these two steps.
public enum HKDF<H: HashFunction> {
    /// `HKDF-Extract(salt, ikm)`: the pseudorandom key, `HMAC-Hash(salt, ikm)`.
    ///
    /// - Parameters:
    ///   - salt: The salt (an empty salt is a string of zeros the digest's length, as HMAC pads it).
    ///   - inputKeyMaterial: The secret, such as a Diffie–Hellman shared secret.
    ///   - key: Room for `H.digestByteCount` bytes.
    @export(implementation)
    public static func extract(salt: RawSpan, inputKeyMaterial: RawSpan, into key: inout MutableRawSpan) {
        HMAC<H>.authenticationCode(for: inputKeyMaterial, key: salt, into: &key)
    }

    /// `HKDF-Expand(prk, info, L)`, with `L` the output's length.
    ///
    /// For several outputs from one key, an ``Expander`` keys the HMAC once.
    ///
    /// - Parameters:
    ///   - pseudorandomKey: The key from ``extract(salt:inputKeyMaterial:into:)``.
    ///   - info: Context binding the output to its use (TLS 1.3's `HkdfLabel`).
    ///   - output: Where the keying material goes; at most 255 digests long.
    /// - Precondition: `output` is at most `255 × H.digestByteCount` bytes.
    @export(implementation)
    public static func expand(pseudorandomKey: RawSpan, info: RawSpan, into output: inout MutableRawSpan) {
        var expander = Expander(pseudorandomKey: pseudorandomKey)
        expander.expand(info: info, into: &output)
        expander.wipe()
    }

    /// `HKDF-Expand` from one pseudorandom key, any number of times: the HMAC keyed with it is made once (two
    /// compressions of the hash) and copied for each output, where ``HKDF/expand(pseudorandomKey:info:into:)``
    /// keys a new one per call. For key schedules that derive several keys from one secret (TLS 1.3's traffic key
    /// and IV, an archive's per-segment keys).
    ///
    /// ```swift
    /// var expander = HKDF<SHA256>.Expander(salt: salt, inputKeyMaterial: sharedSecret)
    /// expander.expand(info: keyLabel, into: &key)
    /// expander.expand(info: ivLabel, into: &iv)
    /// expander.wipe()
    /// ```
    public struct Expander: Sendable, BitwiseCopyable {
        /// The HMAC keyed with the pseudorandom key.
        @export(implementation) var keyed: HMAC<H>

        /// Clears the keyed HMAC with a store the optimizer keeps: after the last output. The expander can't be used
        /// afterwards.
        @export(implementation)
        public mutating func wipe() { keyed.wipe() }

        /// An expander for a pseudorandom key: one from ``HKDF/extract(salt:inputKeyMaterial:into:)``, or a secret
        /// that already is one (TLS 1.3's).
        ///
        /// - Parameter pseudorandomKey: The key.
        @export(implementation)
        public init(pseudorandomKey: RawSpan) {
            keyed = HMAC(key: pseudorandomKey)
        }

        /// An expander for `HKDF-Extract(salt, ikm)`'s pseudorandom key.
        ///
        /// - Parameters:
        ///   - salt: The salt (an empty salt is a string of zeros the digest's length, as HMAC pads it).
        ///   - inputKeyMaterial: The secret, such as a Diffie–Hellman shared secret.
        @export(implementation)
        public init(salt: RawSpan, inputKeyMaterial: RawSpan) {
            var key = InlineArray<64, UInt8>(repeating: 0) // The largest digest: SHA-512's.
            var span = key.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            var used = bytes._mutatingExtracting(0..<H.digestByteCount)
            HKDF.extract(salt: salt, inputKeyMaterial: inputKeyMaterial, into: &used)
            keyed = HMAC(key: key.span.bytes.extracting(first: H.digestByteCount))
            secureZero(&key)
        }

        /// `HKDF-Expand(prk, info, L)`, with `L` the output's length.
        ///
        /// - Parameters:
        ///   - info: Context binding the output to its use (TLS 1.3's `HkdfLabel`).
        ///   - output: Where the keying material goes; at most 255 digests long.
        /// - Precondition: `output` is at most `255 × H.digestByteCount` bytes.
        @export(implementation)
        public func expand(info: RawSpan, into output: inout MutableRawSpan) {
            let digestByteCount = H.digestByteCount
            precondition(output.byteCount <= 255 &* digestByteCount, "HKDF-Expand makes at most 255 digests")
            var previous = InlineArray<64, UInt8>(repeating: 0)
            var previousCount = 0
            var counter: UInt8 = 1
            var offset = 0
            while offset < output.byteCount {
                // T(i) = HMAC(prk, T(i-1) ‖ info ‖ i).
                var mac = keyed
                mac.update(previous.span.bytes.extracting(first: previousCount))
                mac.update(info)
                let index = InlineArray<1, UInt8>(repeating: counter)
                mac.update(index.span.bytes)
                var span = previous.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                mac.finalize(into: &bytes)
                mac.wipe()
                previousCount = digestByteCount
                let take = min(digestByteCount, output.byteCount &- offset)
                output.copyBytes(from: previous.span.bytes.extracting(first: take), toByteOffset: offset)
                offset &+= take
                counter &+= 1
            }
            secureZero(&previous)
        }
    }
}
